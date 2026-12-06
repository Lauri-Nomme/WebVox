import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:webvox/core/services/audio_route_service.dart';
import 'package:webvox/core/services/voice_sync_service.dart';
import 'package:webvox/core/utils/tts_sentence_splitter.dart';
import 'package:webvox/core/utils/tts_text_normalizer.dart';
import 'package:webvox/data/database/voice_dao.dart';
import 'package:webvox/domain/repositories/settings_repository.dart';

// ─── Status ──────────────────────────────────────────────────────────────────

enum TtsStatus { idle, loading, playing, paused, stopped, error }

// ─── State ────────────────────────────────────────────────────────────────────

const Object _keep = Object();

class TtsState {
  final TtsStatus status;
  final int currentIndex;
  final int total;
  final double speed;
  final String language;
  final String? errorMessage;

  /// Char offset of the word start within the current paragraph's display text.
  /// -1 when no word is currently highlighted.
  final int wordStart;

  /// Char offset of the word end (exclusive) within the current paragraph's
  /// display text. -1 when no word is currently highlighted.
  final int wordEnd;

  /// Currently active voice name. Empty string = system default.
  final String voiceName;

  /// When the current utterance was handed to the engine. Non-null while the
  /// engine is still synthesizing and no audio has been produced yet.
  final DateTime? startingSince;

  /// How long the engine took to produce the first word of the last utterance.
  /// This is the lower-layer (synthesis) latency, not the app's own delay.
  final int? lastStartLatencyMs;

  const TtsState({
    required this.status,
    required this.currentIndex,
    required this.total,
    required this.speed,
    required this.language,
    this.errorMessage,
    this.wordStart = -1,
    this.wordEnd = -1,
    this.voiceName = '',
    this.startingSince,
    this.lastStartLatencyMs,
  });

  const TtsState.initial()
    : status = TtsStatus.idle,
      currentIndex = 0,
      total = 0,
      speed = 0.5,
      language = 'en-US',
      errorMessage = null,
      wordStart = -1,
      wordEnd = -1,
      voiceName = '',
      startingSince = null,
      lastStartLatencyMs = null;

  bool get isPlaying => status == TtsStatus.playing;
  bool get isPaused => status == TtsStatus.paused;

  /// Playback was requested but the engine has not produced audio yet. Neural
  /// engines synthesize the first utterance before playing it, which can take
  /// seconds; the UI shows a spinner instead of a silent "pause" button.
  bool get isStarting => status == TtsStatus.loading;
  bool get isActive =>
      status == TtsStatus.playing ||
      status == TtsStatus.paused ||
      status == TtsStatus.loading;

  TtsState copyWith({
    TtsStatus? status,
    int? currentIndex,
    int? total,
    double? speed,
    String? language,
    String? errorMessage,
    int? wordStart,
    int? wordEnd,
    String? voiceName,
    Object? startingSince = _keep,
    Object? lastStartLatencyMs = _keep,
  }) => TtsState(
    status: status ?? this.status,
    currentIndex: currentIndex ?? this.currentIndex,
    total: total ?? this.total,
    speed: speed ?? this.speed,
    language: language ?? this.language,
    errorMessage: errorMessage,
    wordStart: wordStart ?? this.wordStart,
    wordEnd: wordEnd ?? this.wordEnd,
    voiceName: voiceName ?? this.voiceName,
    startingSince:
        identical(startingSince, _keep)
            ? this.startingSince
            : startingSince as DateTime?,
    lastStartLatencyMs:
        identical(lastStartLatencyMs, _keep)
            ? this.lastStartLatencyMs
            : lastStartLatencyMs as int?,
  );
}

// ─── Audio Handler (owns FlutterTts, drives notification) ────────────────────

class TtsAudioHandler extends BaseAudioHandler {
  final FlutterTts _tts = FlutterTts();

  List<String> _paragraphs = [];
  int _currentIndex = 0;

  /// Char offset within the current paragraph's display text where speaking
  /// started. Used to convert TTS progress offsets back to absolute positions.
  int _startOffset = 0;

  /// Sentence-by-sentence speaking (see [setChunking]). Off by default; when
  /// enabled the current paragraph is split into sentence chunks so audio
  /// starts after the first sentence instead of after the whole paragraph.
  bool _chunking = false;
  List<TtsChunk> _chunks = const [];
  int _chunkIndex = 0;

  /// When the current utterance was sent to the engine, and the safety timer
  /// that flips the UI to "playing" for engines that never report a start.
  DateTime? _speakSentAt;
  Timer? _startFallbackTimer;



  double _speed = 0.5;
  String _language = 'en-US';
  String _voiceName = '';
  String _voiceLocale = '';
  String _engineName = '';

  final _stateCtrl = StreamController<TtsState>.broadcast();
  TtsState _ttsState = const TtsState.initial();
  final _initCompleter = Completer<void>();

  TtsState get currentTtsState => _ttsState;
  Stream<TtsState> get ttsStateStream => _stateCtrl.stream;
  Future<void> get initialized => _initCompleter.future;

  TtsAudioHandler() {
    _init()
        .then((_) {
          if (!_initCompleter.isCompleted) _initCompleter.complete();
        })
        .catchError((e) {
          if (!_initCompleter.isCompleted) _initCompleter.complete();
        });
  }

  Future<void> _init() async {
    await _tts.setLanguage(_language);
    await _tts.setSpeechRate(_speed);
    await _tts.setVolume(1.0);
    await _tts.setPitch(1.0);
    // Do NOT sync the voice catalogue here. It walks every voice of the
    // currently bound engine (474 for Google TTS) and writes them to the DB,
    // which took ~16 s on device and blocked `initialized` — and therefore the
    // first `play()`. The engine is applied right after this, and the
    // catalogue is synced there for the engine that is actually used.

    // Word-level progress (Android 8+, iOS)
    // `onStart` fires when the engine begins, which on buffering engines is
    // still before any audio is audible. The real moment is the first progress
    // (word) callback; see setProgressHandler. This handler only acts as a
    // short safety net for engines that report a start but no word ranges.
    _tts.setStartHandler(() {
      final sentAt = _speakSentAt;
      final ms = sentAt == null ? -1 : DateTime.now().difference(sentAt).inMilliseconds;
      debugPrint('[WebVox][TTS] engine onStart after ${ms}ms '
          '(paragraph=$_currentIndex chunk=$_chunkIndex/${_chunks.length})');
      _startFallbackTimer?.cancel();
      // With HayaiTTS >= this build onStart fires when the first synthesised
      // chunk is handed to the framework, i.e. when audio really starts.
      if (_ttsState.status == TtsStatus.loading) {
        _speakSentAt = null;
        _emit(
          _ttsState.copyWith(
            status: TtsStatus.playing,
            startingSince: null,
            lastStartLatencyMs: ms >= 0 ? ms : _keep,
          ),
        );
      }
    });

    _tts.setProgressHandler((String text, int start, int end, String word) {
      // start/end are relative to the spoken text (which may be trimmed).
      // Add the paragraph offset and, when chunking, the chunk offset.
      int? latencyMs;
      final sentAt = _speakSentAt;
      if (sentAt != null) {
        latencyMs = DateTime.now().difference(sentAt).inMilliseconds;
        _speakSentAt = null;
        _startFallbackTimer?.cancel();
        debugPrint(
          '[WebVox][TTS] audio started after ${latencyMs}ms '
          '(paragraph=$_currentIndex chunk=$_chunkIndex/${_chunks.length})',
        );
      }
      _emit(
        _ttsState.copyWith(
          status:
              latencyMs != null && _ttsState.status == TtsStatus.loading
                  ? TtsStatus.playing
                  : null,
          wordStart: _startOffset + _chunkOffset + start,
          wordEnd: _startOffset + _chunkOffset + end,
          startingSince: latencyMs != null ? null : _keep,
          lastStartLatencyMs: latencyMs ?? _keep,
        ),
      );
    });

    _tts.setCompletionHandler(() {
      debugPrint('[WebVox][TTS] utterance done '
          '(paragraph=$_currentIndex chunk=$_chunkIndex/${_chunks.length})');
      if (_chunking && _chunkIndex + 1 < _chunks.length) {
        _chunkIndex++;
        _emit(
          _ttsState.copyWith(
            status: TtsStatus.loading,
            startingSince: DateTime.now(),
            wordStart: -1,
            wordEnd: -1,
          ),
        );
        _speakChunk();
        return;
      }
      final next = _currentIndex + 1;
      if (next < _paragraphs.length) {
        _currentIndex = next;
        _startOffset = 0; // subsequent paragraphs always start at 0
        _emit(
          _ttsState.copyWith(
            status: TtsStatus.loading,
            startingSince: DateTime.now(),
            currentIndex: next,
            wordStart: -1,
            wordEnd: -1,
          ),
        );
        _speakCurrent();
      } else {
        _currentIndex = 0;
        _startOffset = 0;
        _emit(
          _ttsState.copyWith(
            status: TtsStatus.idle,
            currentIndex: 0,
            wordStart: -1,
            wordEnd: -1,
          ),
        );
        _publishPlaybackState(AudioProcessingState.completed, false);
      }
    });

    _tts.setErrorHandler((msg) {
      _emit(
        _ttsState.copyWith(
          status: TtsStatus.error,
          errorMessage: msg?.toString(),
          wordStart: -1,
          wordEnd: -1,
        ),
      );
    });
  }

  Future<void> _syncVoicesWithDatabase() async {
    try {
      final raw = await _tts.getVoices;
      if (raw == null) {
        _debugPrintLong('[WebVox][TTS] getVoices returned null');
        return;
      }

      final voices = raw is List ? raw : [raw];

      // ── Log (kept for debugging) ──────────────────────────────────────────
      final buffer =
          StringBuffer()
            ..writeln('[WebVox][TTS] Available voices: ${voices.length}')
            ..writeln('[WebVox][TTS] Raw getVoices type: ${raw.runtimeType}');

      for (var i = 0; i < voices.length; i++) {
        final voice = voices[i];
        buffer.writeln('[WebVox][TTS] Voice #${i + 1}');
        buffer.writeln('[WebVox][TTS]   type: ${voice.runtimeType}');
        if (voice is Map) {
          final normalized = voice.map(
            (key, value) => MapEntry(key.toString(), value?.toString()),
          );
          buffer.writeln('[WebVox][TTS]   keys: ${normalized.keys.join(', ')}');
          buffer.writeln('[WebVox][TTS]   data: ${jsonEncode(normalized)}');
        } else {
          buffer.writeln('[WebVox][TTS]   data: $voice');
        }
      }
      _debugPrintLong(buffer.toString());

      // ── Sync with DB ──────────────────────────────────────────────────────
      final voiceMaps = <Map<String, String>>[];
      for (final v in voices) {
        if (v is Map) {
          voiceMaps.add({
            'name': v['name']?.toString() ?? '',
            'locale': v['locale']?.toString() ?? '',
            'features': v['features']?.toString() ?? '',
            'quality': v['quality']?.toString() ?? '',
          });
        }
      }
      await VoiceSyncService.instance.sync(voiceMaps);
    } catch (e, stackTrace) {
      _debugPrintLong('[WebVox][TTS] Voice sync failed: $e\n$stackTrace');
    }
  }

  void _debugPrintLong(String message) {
    const chunkSize = 800;
    for (var i = 0; i < message.length; i += chunkSize) {
      final end =
          i + chunkSize < message.length ? i + chunkSize : message.length;
      debugPrint(message.substring(i, end));
    }
  }

  // ── Internal helpers ───────────────────────────────────────────────────────

  void _emit(TtsState s) {
    _ttsState = s;
    _stateCtrl.add(s);
    _publishPlaybackState(
      s.isPlaying || s.isPaused
          ? AudioProcessingState.ready
          : AudioProcessingState.idle,
      s.isPlaying,
    );
  }

  void _publishPlaybackState(AudioProcessingState proc, bool playing) {
    playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.rewind,
          playing ? MediaControl.pause : MediaControl.play,
          MediaControl.fastForward,
        ],
        systemActions: const {MediaAction.rewind, MediaAction.fastForward},
        androidCompactActionIndices: const [0, 1, 2],
        processingState: proc,
        playing: playing,
        updatePosition: Duration(seconds: _ttsState.currentIndex),
        bufferedPosition: Duration(seconds: _ttsState.currentIndex),
        speed: _speed,
        updateTime: DateTime.now(),
      ),
    );
  }

  /// Char offset of the chunk currently being spoken inside the paragraph.
  int get _chunkOffset =>
      _chunking && _chunkIndex < _chunks.length ? _chunks[_chunkIndex].start : 0;

  Future<void> _speakCurrent() async {
    if (_currentIndex >= _paragraphs.length) return;
    var text = _paragraphs[_currentIndex].replaceFirst(RegExp(r'^##\s*'), '');
    if (_startOffset > 0 && _startOffset < text.length) {
      text = text.substring(_startOffset);
    } else {
      _startOffset = 0;
    }

    if (_chunking) {
      final chunks = splitTtsSentences(text);
      debugPrint(
        '[WebVox][TTS] chunking paragraph=$_currentIndex chunks=${chunks.length} '
        'chars=${text.length}',
      );
      if (chunks.length > 1) {
        _chunks = chunks;
        _chunkIndex = 0;
        await _speakChunk();
        return;
      }
    }
    _chunks = const [];
    _chunkIndex = 0;
    debugPrint('[WebVox][TTS] chunking off (single utterance) chars=${text.length}');
    // Engines read initials ("Robert J. Green"), dotted initialisms and links
    // literally — fix the spoken form, not the stored article text.
    await _speakWithTiming(TtsTextNormalizer.normalize(text));
  }

  Future<void> _speakChunk() async {
    if (_chunkIndex >= _chunks.length) return;
    await _speakWithTiming(TtsTextNormalizer.normalize(_chunks[_chunkIndex].text));
  }

  /// Sends [text] to the engine and starts the latency clock used to drive the
  /// "Preparing voice…" indicator until the first word is reported.
  Future<void> _speakWithTiming(String text) async {
    _speakSentAt = DateTime.now();
    _startFallbackTimer?.cancel();
    _emit(_ttsState.copyWith(startingSince: _speakSentAt));
    await _tts.speak(text);
  }



  /// Enables or disables sentence-by-sentence speaking. Restarts the current
  /// paragraph when playback is running so the change is audible immediately.
  /// Re-reads the current engine's voice catalogue into the database.
  Future<void> refreshVoices() => _syncVoicesWithDatabase();

  Future<void> setChunking(bool enabled) async {
    if (_chunking == enabled) return;
    _chunking = enabled;
    _chunks = const [];
    _chunkIndex = 0;
    if (_ttsState.isPlaying) {
      await _tts.stop();
      _startOffset = 0;
      await _speakCurrent();
    }
  }

  // ── Public API ─────────────────────────────────────────────────────────────

  /// Returns available TTS engines on the device (Android only).
  Future<List<Map<String, String>>> getEngines() async {
    try {
      final raw = await _tts.getEngines;
      debugPrint('[WebVox][TTS] engines=$raw');
      if (raw == null) return [];
      final result = <Map<String, String>>[];
      for (final e in raw as List) {
        final name = e.toString();
        if (name.isNotEmpty) result.add({'name': name});
      }
      return result;
    } catch (_) {
      return [];
    }
  }

  Future<void> setEngine(String engineName) async {
    _engineName = engineName;
    if (engineName.isNotEmpty) {
      await _tts.setEngine(engineName);
      // Re-apply language after engine switch
      await _tts.setLanguage(_language);
      await _tts.setSpeechRate(_speed);
      // flutter_tts lists voices of the *current* engine, so the catalogue has
      // to be re-read after the switch — otherwise the Voice picker keeps
      // showing the previous engine's voices (e.g. Google's while HayaiTTS
      // is selected).
      await _syncVoicesWithDatabase();
    }
    _emit(_ttsState);
    if (_ttsState.isPlaying) {
      await _tts.stop();
      _startOffset = 0;
      await _speakCurrent();
    }
  }

  /// Speaks a short test phrase using the current engine/voice/language.
  Future<void> speakTest() async {
    await _tts.stop();
    if (_engineName.isNotEmpty) {
      await _tts.setEngine(_engineName);
    }
    if (_voiceName.isNotEmpty) {
      await _tts.setVoice({
        'name': _voiceName,
        'locale': _voiceLocale.isNotEmpty ? _voiceLocale : _language,
      });
    }
    await _tts.speak('This is a voice test.');
  }

  /// Returns voices available on the device filtered to [locale]'s language,
  /// enriched with a `display_name` key from the database.
  Future<List<Map<String, String>>> getVoicesForLocale(String locale) async {
    final raw = await _tts.getVoices;
    if (raw == null) return [];
    final langCode = locale.split('-')[0].split('_')[0].toLowerCase();

    // Load display names from DB for fast lookup
    final allDbVoices = await VoiceDao.instance.getAll();
    final displayNameMap = {for (final v in allDbVoices) v.name: v.displayName};

    final result = <Map<String, String>>[];
    for (final v in raw as List) {
      final map = v as Map;
      final name = map['name'] as String? ?? '';
      final vLocale = map['locale'] as String? ?? '';
      if (name.isNotEmpty && vLocale.toLowerCase().startsWith(langCode)) {
        result.add({
          'name': name,
          'locale': vLocale,
          'display_name': displayNameMap[name] ?? name,
        });
      }
    }
    return result;
  }

  Future<void> setVoice(String voiceName, String locale) async {
    _voiceName = voiceName;
    _voiceLocale = locale;
    if (voiceName.isNotEmpty) {
      await _tts.setVoice({'name': voiceName, 'locale': locale});
    }
    _emit(_ttsState.copyWith(voiceName: voiceName));
    if (_ttsState.isPlaying) {
      await _tts.stop();
      _startOffset = 0;
      await _speakCurrent();
    }
  }

  Future<void> loadAndPlay({
    required List<String> paragraphs,
    required int startIndex,
    int wordOffset = 0,
    String? language,
    String? articleTitle,
  }) async {
    await _tts.stop();
    _paragraphs = paragraphs;
    _currentIndex = startIndex.clamp(0, paragraphs.length - 1);
    _startOffset = wordOffset;

    if (language != null && language != _language) {
      _language = language;
      await _tts.setLanguage(language);
    }

    if (_voiceName.isNotEmpty) {
      await _tts.setVoice({
        'name': _voiceName,
        'locale': _voiceLocale.isNotEmpty ? _voiceLocale : _language,
      });
    }

    if (articleTitle != null) {
      mediaItem.add(
        MediaItem(
          id: startIndex.toString(),
          title: articleTitle,
          artist: 'WebVox',
          duration: Duration(seconds: paragraphs.length),
        ),
      );
    }

    _emit(
      _ttsState.copyWith(
        status: TtsStatus.loading,
        currentIndex: _currentIndex,
        total: paragraphs.length,
        language: _language,
        errorMessage: null,
        wordStart: -1,
        wordEnd: -1,
      ),
    );
    await _speakCurrent();
  }

  /// Replaces the playback queue without interrupting the current utterance.
  /// New content starts after the current paragraph finishes naturally.
  /// Use for seamless background navigation (avoids re-acquiring audio focus).
  Future<void> transitionToContent({
    required List<String> paragraphs,
    String? language,
    String? articleTitle,
  }) async {
    _paragraphs = paragraphs;
    _currentIndex = -1; // completion handler increments to 0
    _startOffset = 0;

    if (language != null && language != _language) {
      _language = language;
      await _tts.setLanguage(language);
    }

    if (articleTitle != null) {
      mediaItem.add(
        MediaItem(
          id: '0',
          title: articleTitle,
          artist: 'WebVox',
          duration: Duration(seconds: paragraphs.length),
        ),
      );
    }

    _emit(
      _ttsState.copyWith(
        currentIndex: 0,
        total: paragraphs.length,
        wordStart: -1,
        wordEnd: -1,
      ),
    );
  }

  @override
  Future<void> setSpeed(double speed) async {
    _speed = speed;
    _chunks = const [];
    _chunkIndex = 0;
    await _tts.setSpeechRate(speed);
    _emit(_ttsState.copyWith(speed: speed));
    if (_ttsState.isPlaying) {
      await _tts.stop();
      _startOffset = 0; // restart from beginning of current paragraph
      await _speakCurrent();
    }
  }

  Future<void> setLanguage(String language) async {
    _language = language;
    await _tts.setLanguage(language);
    _emit(_ttsState.copyWith(language: language));
    if (_ttsState.isPlaying) {
      await _tts.stop();
      _startOffset = 0;
      await _speakCurrent();
    }
  }

  // ── BaseAudioHandler overrides (notification button handlers) ──────────────

  @override
  Future<void> play() async {
    if (_ttsState.isPaused) {
      _emit(_ttsState.copyWith(status: TtsStatus.loading));
      _startOffset = 0; // resume restarts current paragraph
      await _speakCurrent();
    }
  }

  @override
  Future<void> pause() async {
    if (_ttsState.isPlaying) {
      _chunks = const [];
      _chunkIndex = 0;
      // Stop the engine so that resume (play) restarts from the beginning of
      // the current paragraph — keeping audio and word-highlight in sync.
      await _tts.stop();
      _startOffset = 0;
      _emit(
        _ttsState.copyWith(
          status: TtsStatus.paused,
          wordStart: -1,
          wordEnd: -1,
        ),
      );
    }
  }

  @override
  Future<void> stop() async {
    await _tts.stop();
    _chunks = const [];
    _chunkIndex = 0;
    _currentIndex = 0;
    _startOffset = 0;
    _emit(
      _ttsState.copyWith(
        status: TtsStatus.stopped,
        currentIndex: 0,
        wordStart: -1,
        wordEnd: -1,
      ),
    );
  }

  @override
  Future<void> skipToNext() async {
    if (_paragraphs.isEmpty) return;
    await _tts.stop();
    _currentIndex = (_currentIndex + 1).clamp(0, _paragraphs.length - 1);
    _startOffset = 0;
    _emit(
      _ttsState.copyWith(
        currentIndex: _currentIndex,
        status: TtsStatus.loading,
        wordStart: -1,
        wordEnd: -1,
      ),
    );
    await _speakCurrent();
  }

  @override
  Future<void> skipToPrevious() async {
    if (_paragraphs.isEmpty) return;
    await _tts.stop();
    _currentIndex = (_currentIndex - 1).clamp(0, _paragraphs.length - 1);
    _startOffset = 0;
    _emit(
      _ttsState.copyWith(
        currentIndex: _currentIndex,
        status: TtsStatus.loading,
        wordStart: -1,
        wordEnd: -1,
      ),
    );
    await _speakCurrent();
  }

  @override
  Future<void> rewind() => _seekBySeconds(-10);

  @override
  Future<void> fastForward() => _seekBySeconds(10);

  Future<void> _seekBySeconds(int seconds) async {
    if (_paragraphs.isEmpty) return;
    // Approximate chars per second: ~12.5 at speed 1.0
    final charsDelta = (12.5 * _speed * seconds.abs()).round();
    await _tts.stop();
    if (seconds < 0) {
      final newOffset = _startOffset - charsDelta;
      if (newOffset > 0) {
        _startOffset = newOffset;
      } else if (_currentIndex > 0) {
        _currentIndex -= 1;
        _startOffset = 0;
      } else {
        _startOffset = 0;
      }
    } else {
      final text = _paragraphs[_currentIndex].replaceFirst(
        RegExp(r'^##\s*'),
        '',
      );
      final newOffset = _startOffset + charsDelta;
      if (newOffset < text.length) {
        _startOffset = newOffset;
      } else if (_currentIndex < _paragraphs.length - 1) {
        _currentIndex += 1;
        _startOffset = 0;
      }
    }
    _emit(
      _ttsState.copyWith(
        currentIndex: _currentIndex,
        status: TtsStatus.loading,
        wordStart: -1,
        wordEnd: -1,
      ),
    );
    await _speakCurrent();
  }
}

// ─── TtsNotifier ─────────────────────────────────────────────────────────────

class TtsNotifier extends StateNotifier<TtsState> {
  final TtsAudioHandler _handler;
  final SettingsRepository _settingsRepo;
  StreamSubscription<TtsState>? _sub;
  StreamSubscription<AudioRouteChange>? _audioRouteSub;
  Timer? _wordTapTimer;

  /// Status last observed, used to detect the transition into [TtsStatus.playing].
  TtsStatus _lastStatus = TtsStatus.idle;

  /// When the current playback session started. Audio-route events arriving
  /// right after playback starts are caused by the TTS engine itself grabbing
  /// the route (e.g. activating A2DP / SCO) and must not pause the reading.
  DateTime _playbackStartedAt = DateTime.fromMillisecondsSinceEpoch(0);

  static const _routeChangeGrace = Duration(milliseconds: 1500);

  /// Completes when the stored engine + voice have been applied to the handler.
  /// Any call to [play] waits on this so the correct voice is used from the
  /// very first utterance, even if the user taps Read immediately after launch.
  final _voiceReady = Completer<void>();

  TtsNotifier(this._handler, this._settingsRepo)
    : super(_handler.currentTtsState) {
    _lastStatus = state.status;
    _sub = _handler.ttsStateStream.listen((s) {
      if (!mounted) return;
      if (s.status == TtsStatus.playing && _lastStatus != TtsStatus.playing) {
        _playbackStartedAt = DateTime.now();
      }
      _lastStatus = s.status;
      state = s;
    });
    _audioRouteSub = AudioRouteService.changes.listen(_onAudioRouteChanged);
    _applyStoredVoice();
  }

  /// Pauses the reading when the sound output changes: Bluetooth switched off,
  /// headset unplugged, or a new output (headset / Bluetooth device) connected.
  void _onAudioRouteChanged(AudioRouteChange change) {
    if (!mounted || !state.isPlaying) return;
    if (DateTime.now().difference(_playbackStartedAt) < _routeChangeGrace) {
      debugPrint('[WebVox][TTS] Ignoring $change (playback just started)');
      return;
    }
    debugPrint('[WebVox][TTS] Pausing reading — $change');
    _handler.pause();
  }

  Future<void> _applyStoredVoice() async {
    debugPrint('[WebVox][TTS] applyStoredVoice: start');
    try {
      await _handler.initialized;
      debugPrint('[WebVox][TTS] applyStoredVoice: handler ready');
      // NOTE: no `mounted` guard here. The notifier is created before the UI
      // subscribes, so `mounted` can still be false at this point — bailing
      // out silently left the app on the system TTS engine (Google) even
      // though a different engine was stored in the settings.
      final settings = await _settingsRepo.getSettings();
      debugPrint(
        '[WebVox][TTS] stored engine="${settings.ttsEngine}" '
        'voice="${settings.ttsVoice}" chunking=${settings.ttsSentenceChunking}',
      );
      if (settings.ttsEngine.isNotEmpty) {
        await _handler.setEngine(settings.ttsEngine);
      } else {
        // No explicit engine: catalogue the system default's voices.
        await _handler.refreshVoices();
      }
      if (mounted) {
        await _handler.setChunking(settings.ttsSentenceChunking);
      }
      if (settings.ttsVoice.isNotEmpty) {
        // Look up the raw TTS locale from the DB so Samsung voices like
        // 'eng-x-lvariant-f00' are restored correctly instead of the
        // BCP-47 ttsLanguage tag (e.g. 'en-US') which TTS engines reject.
        final allVoices = await VoiceDao.instance.getAll();
        final voiceEntry =
            allVoices.where((v) => v.name == settings.ttsVoice).firstOrNull;
        final locale = voiceEntry?.locale ?? settings.ttsLanguage;
        await _handler.setVoice(settings.ttsVoice, locale);
      }
    } catch (e, st) {
      debugPrint('[WebVox][TTS] applyStoredVoice failed: $e\n$st');
    } finally {
      if (!_voiceReady.isCompleted) _voiceReady.complete();
    }
  }

  Future<void> play(
    List<String> paragraphs, {
    int startIndex = 0,
    int wordOffset = 0,
    String? language,
    String? articleTitle,
  }) async {
    await _voiceReady.future;
    return _handler.loadAndPlay(
      paragraphs: paragraphs,
      startIndex: startIndex,
      wordOffset: wordOffset,
      language: language,
      articleTitle: articleTitle,
    );
  }

  /// Replaces the queue without stopping playback — see [TtsAudioHandler.transitionToContent].
  Future<void> transitionToContent(
    List<String> paragraphs, {
    String? language,
    String? articleTitle,
  }) => _handler.transitionToContent(
    paragraphs: paragraphs,
    language: language,
    articleTitle: articleTitle,
  );

  Future<void> pause() => _handler.pause();
  Future<void> resume() => _handler.play();
  Future<void> stop() => _handler.stop();
  Future<void> skipNext() => _handler.skipToNext();
  Future<void> skipPrevious() => _handler.skipToPrevious();
  Future<void> rewind() => _handler.rewind();
  Future<void> fastForward() => _handler.fastForward();
  Future<void> setSpeed(double speed) => _handler.setSpeed(speed);
  Future<void> setChunking(bool enabled) => _handler.setChunking(enabled);
  Future<void> refreshVoices() => _handler.refreshVoices();
  Future<void> setLanguage(String language) => _handler.setLanguage(language);
  Future<void> setVoice(String voiceName, String locale) =>
      _handler.setVoice(voiceName, locale);
  Future<List<Map<String, String>>> getVoicesForLocale(String locale) =>
      _handler.getVoicesForLocale(locale);
  Future<List<Map<String, String>>> getEngines() => _handler.getEngines();
  Future<void> setEngine(String engineName) => _handler.setEngine(engineName);
  Future<void> speakTest() => _handler.speakTest();

  /// Schedule TTS start from a tapped word, cancelling any previous schedule.
  /// Shows immediate visual feedback (paragraph highlight) before playback
  /// actually begins after [delay].
  void schedulePlayFromWord({
    required List<String> paragraphs,
    required int paragraphIndex,
    required int charOffset,
    String? language,
    String? articleTitle,
    Duration delay = const Duration(seconds: 2),
  }) {
    _wordTapTimer?.cancel();
    _wordTapTimer = Timer(delay, () {
      play(
        paragraphs,
        startIndex: paragraphIndex,
        wordOffset: charOffset,
        language: language,
        articleTitle: articleTitle,
      );
    });
  }

  void cancelScheduledPlay() {
    _wordTapTimer?.cancel();
    _wordTapTimer = null;
  }

  @override
  void dispose() {
    _wordTapTimer?.cancel();
    _sub?.cancel();
    _audioRouteSub?.cancel();
    super.dispose();
  }
}
