import 'package:flutter_test/flutter_test.dart';
import 'package:webvox/core/utils/html_parser.dart';

void main() {
  group('HtmlParser single paragraph post-processing', () {
    test('splits one multi-sentence paragraph into separate paragraphs', () {
      final article = HtmlParser().parse('''
        <html>
          <body>
            <article>
              <p>First sentence has enough content. Second sentence also has enough content! Third sentence is here?</p>
            </article>
          </body>
        </html>
        ''', 'https://example.com/article');

      expect(article.paragraphs, [
        'First sentence has enough content.',
        'Second sentence also has enough content!',
        'Third sentence is here?',
      ]);
    });

    test('duplicates one single-sentence paragraph', () {
      final article = HtmlParser().parse('''
        <html>
          <body>
            <article>
              <p>This is one sentence with enough content to keep.</p>
            </article>
          </body>
        </html>
        ''', 'https://example.com/article');

      expect(article.paragraphs, [
        'This is one sentence with enough content to keep.',
        'This is one sentence with enough content to keep.',
      ]);
    });

    test('leaves multiple existing paragraphs unchanged', () {
      final article = HtmlParser().parse('''
        <html>
          <body>
            <article>
              <p>First paragraph has enough content.</p>
              <p>Second paragraph has enough content.</p>
            </article>
          </body>
        </html>
        ''', 'https://example.com/article');

      expect(article.paragraphs, [
        'First paragraph has enough content.',
        'Second paragraph has enough content.',
      ]);
    });
  });

  group('HtmlParser noise filtering', () {
    test('keeps content when <body> has a conditional theme class', () {
      final article = HtmlParser().parse('''
        <html>
          <body class="wp-singular single single-post has-tertiary-menu no-sidebar">
            <article class="post-123 post type-post">
              <p>The Nvidia story starts with a serial number in a Shanghai loan file.</p>
              <p>Regulators noticed the pattern months later.</p>
            </article>
          </body>
        </html>
        ''', 'https://example.com/article');

      expect(article.paragraphs, [
        'The Nvidia story starts with a serial number in a Shanghai loan file.',
        'Regulators noticed the pattern months later.',
      ]);
    });

    test('keeps content inside a wrapper with a conditional theme class', () {
      final article = HtmlParser().parse('''
        <html>
          <body>
            <div class="site-wrap has-tertiary-menu">
              <main>
                <p>The first paragraph of the story is readable.</p>
                <p>The second paragraph of the story is readable too.</p>
              </main>
            </div>
          </body>
        </html>
        ''', 'https://example.com/article');

      expect(article.paragraphs.length, 2);
    });

    test('still strips advertising and navigation chrome', () {
      final article = HtmlParser().parse('''
        <html>
          <body class="has-menu">
            <article>
              <p>This is the real article text and it is long enough to keep.</p>
              <p>This is another real paragraph of the article body.</p>
            </article>
            <div class="ad-banner"><p>Buy this product right now, limited offer.</p></div>
            <aside class="related-posts"><p>Another article you might also enjoy reading.</p></aside>
          </body>
        </html>
        ''', 'https://example.com/article');

      expect(article.paragraphs, [
        'This is the real article text and it is long enough to keep.',
        'This is another real paragraph of the article body.',
      ]);
    });

    test('falls back to an unfiltered parse when noise removal eats the page', () {
      final article = HtmlParser().parse('''
        <html>
          <body>
            <div class="related">
              <p>This paragraph lives under a misleading wrapper class.</p>
              <p>It should still be read by the fallback parse.</p>
            </div>
          </body>
        </html>
        ''', 'https://example.com/article');

      expect(article.paragraphs, [
        'This paragraph lives under a misleading wrapper class.',
        'It should still be read by the fallback parse.',
      ]);
    });
  });
}
