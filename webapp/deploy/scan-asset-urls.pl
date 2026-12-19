#!/usr/bin/env perl
# Lists the URLs in the website's pages, stylesheets and scripts, for
# test-third-party-assets.sh. Core Perl only, so the deploy runner needs
# nothing else. A file ending in .css is read as a stylesheet, one ending in
# .js or .mjs as a script, and anything else as a page.
#
#   scan-asset-urls.pl remote FILE...
#     Every absolute URL ("https://host", "http://host", "//host") that is not
#     in a context that only names it: <a>/<area> href, <link> with a rel that
#     fetches nothing (canonical, alternate, ...), <meta> content other than
#     a refresh, xmlns declarations, alt/title/aria-* text, data-* attributes
#     whose name does not suggest a resource, the JSON-LD block, HTML
#     comments, text between tags, and stylesheet comments. Anything else may make a browser contact
#     another origin and is printed. Scripts are scanned too: HTML inside a
#     script's strings is checked like page markup, and a URL that begins a
#     JavaScript string or directly follows "=", "(", ",", "+", "[" or ":" is
#     printed, while one inside prose (after a space or ">") is taken as
#     displayed text.
#     URLs are matched as the browser reads them: character references in an
#     attribute value ("&#47;", "&sol;") and escapes in a script ("\/",
#     "\x2f", "\u002f", "\u{2f}") are decoded first.
#
#   scan-asset-urls.pl refs FILE...
#     Every reference a browser fetches (script src, stylesheet and icon
#     links, img/source/video/audio/iframe/embed/track/input src, poster,
#     srcset, object data, SVG image/use/feImage href, css url() and @import),
#     local or not, so the caller can check that each local one resolves.
#
# Output: one "kind<TAB>url<TAB>file" line per URL.
use strict;
use warnings;

my $mode = shift @ARGV // '';
die "usage: scan-asset-urls.pl remote|refs FILE...\n" unless $mode eq 'remote' || $mode eq 'refs';

# Host names need a dot so that a JavaScript "//comment" is not a URL.
my $URL = qr{(?<![\w.:/\-])((?:https?:)?//(?:[A-Za-z0-9-]+\.)+[A-Za-z0-9-]+(?::\d+)?[^\s"'`()<>\\]*)}i;

my $NONFETCH_REL = qr/^(?:canonical|alternate|author|license|me|help|next|prev|bookmark|external|nofollow|noopener|noreferrer|\s)+$/i;
my $FETCH_TAGS   = qr/^(?:img|iframe|source|video|audio|embed|track|input|script)$/i;
my $SVG_REF_TAGS = qr/^(?:image|use|feimage)$/i;

my $file;
sub out { my ($kind, $url) = @_; print "$kind\t$url\t$file\n"; }

# Only ASCII is decoded: every character that turns text into a URL is
# ASCII, and leaving the rest as written keeps the output in the file's own
# bytes. The named references are the ones that stand for such characters.
my %NAMED_REF = (
    amp => '&', apos => "'", colon => ':', commat => '@', equals => '=', gt => '>',
    lpar => '(', lt => '<', newline => "\n", num => '#', percnt => '%', period => '.',
    quest => '?', quot => '"', rpar => ')', sol => '/', tab => "\t",
);
sub ascii_or { my ($cp, $as_written) = @_; $cp < 0x80 ? chr($cp) : $as_written }

# One pass, as a browser decodes, so "&amp;#47;" stays the text "&#47;". A
# numeric reference needs no closing ";"; none of the named ones listed is
# decoded without it.
sub decode_refs {
    my ($v) = @_;
    $v =~ s{(&(?:#[xX]0*([0-9A-Fa-f]{1,6});?|#0*([0-9]{1,7});?|([A-Za-z][A-Za-z0-9]*);))}{
        defined $2 ? ascii_or(hex $2, $1)
      : defined $3 ? ascii_or($3, $1)
      : exists $NAMED_REF{$4} ? $NAMED_REF{$4} : $1
    }ge;
    return $v;
}

sub attributes {
    my ($text) = @_;
    my @attrs;
    while ($text =~ /([^\s=\/>"']+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>"']+)))?/g) {
        push @attrs, [lc $1, decode_refs($2 // $3 // $4 // '')];
    }
    return @attrs;
}

# A backslash before punctuation in a JavaScript string stands for the
# punctuation itself ("https:\/\/" is "https://"). One pass, so "\\/" stays
# a backslash followed by a slash.
sub unescape_js {
    my ($js) = @_;
    $js =~ s{(\\(?:x([0-9A-Fa-f]{2})|u([0-9A-Fa-f]{4})|u\{0*([0-9A-Fa-f]{1,6})\}|([^\w\s\\])|\\))}{
        my $cp = defined $2 ? hex $2 : defined $3 ? hex $3 : defined $4 ? hex $4 : undef;
        defined $cp ? ascii_or($cp, $1) : defined $5 ? $5 : $1
    }ge;
    return $js;
}

sub css_text {
    my ($kind, $css) = @_;
    $css =~ s{/\*.*?\*/}{ }gs;
    if ($mode eq 'remote') {
        # A data: URI is inline; any namespace URL inside it is not fetched.
        $css =~ s{url\(\s*(["']?)data:.*?\1\s*\)}{ }gis;
        out("$kind", $1) while $css =~ /$URL/g;
    } else {
        while ($css =~ /\burl\(\s*(["']?)([^"')]+)\1\s*\)/gi) { out("$kind:url", $2) }
        while ($css =~ /\@import\s+(?:url\()?\s*["']?([^"')\s;]+)/gi) { out("$kind:import", $1) }
    }
}

sub js_text {
    my ($kind, $js) = @_;
    $js = unescape_js($js);
    # Markup in a script's template strings is checked like page markup, then
    # blanked so its attributes are not read as JavaScript.
    $js =~ s{(<[a-zA-Z][\w:-]*\s(?:[^<>"']|"[^"<>]*"|'[^'<>]*')*>)}{ tag("$kind:markup", $1); ' ' x length($1) }ge;
    return unless $mode eq 'remote';
    $js =~ s{/\*.*?\*/}{ }gs;
    while ($js =~ /$URL/g) {
        my $url = $1;
        out("$kind:code", $url) if substr($js, 0, $-[1]) =~ /[\"'`=(,+\[:]\z/;
    }
}

sub tag {
    my ($kind, $markup) = @_;
    my ($name, $rest) = $markup =~ /^<([a-zA-Z][\w:-]*)(.*?)\/?>$/s or return;
    $name = lc $name;
    my @attrs = attributes($rest);
    my %a = map { $_->[0] => $_->[1] } @attrs;
    my $ctx = $kind eq 'page' ? $name : "$kind:$name";

    if ($mode eq 'refs') {
        for my $attr (@attrs) {
            my ($n, $v) = @$attr;
            next if $v eq '';
            if ($n eq 'style') { css_text("$ctx:style", $v); next }
            if ($n eq 'srcset') {
                for my $c (split /,/, $v) { my ($u) = $c =~ /^\s*(\S+)/; out("$ctx:srcset", $u) if $u }
                next;
            }
            if (($n eq 'src' && $name =~ $FETCH_TAGS) || $n eq 'poster'
                || ($n eq 'data' && $name eq 'object')
                || (($n eq 'href' || $n eq 'xlink:href') && $name =~ $SVG_REF_TAGS)) {
                out($ctx, $v);
            }
            if ($n eq 'href' && $name eq 'link') {
                my $rel = lc($a{rel} // '');
                out("link:$rel", $v) unless $rel =~ $NONFETCH_REL;
            }
        }
        return;
    }

    for my $attr (@attrs) {
        my ($n, $v) = @$attr;
        # Before the URL test: an escape in a handler only becomes a URL once
        # js_text decodes it.
        if ($n eq 'style') { css_text("$ctx:style", $v); next }
        if ($n =~ /^on/)   { js_text("$ctx:$n", $v); next }
        next unless $v =~ $URL;
        next if ($name eq 'a' || $name eq 'area') && ($n eq 'href' || $n eq 'xlink:href');
        next if $name eq 'link' && $n eq 'href' && ($a{rel} // '') =~ $NONFETCH_REL;
        # <meta http-equiv="refresh" content="0;url=..."> navigates to its URL.
        next if $name eq 'meta' && $n eq 'content' && ($a{'http-equiv'} // '') !~ /^\s*refresh\s*$/i;
        next if $n =~ /^xmlns(?::|$)/ || $n =~ /^(?:alt|title|placeholder|aria-[\w-]+)$/;
        next if $n =~ /^data-/ && $n !~ /(?:src|href|url|bg|background|poster|image|img)/;
        out("$ctx:$n", $1) while $v =~ /$URL/g;
    }
}

local $/;
for (@ARGV) {
    $file = $_;
    open my $fh, '<', $file or die "$file: $!\n";
    my $text = <$fh>;
    close $fh;

    if ($file =~ /\.css$/)   { css_text('css', $text); next }
    if ($file =~ /\.m?js$/)  { js_text('js', $text); next }

    $text =~ s{<!--.*?-->}{ }gs;
    $text =~ s{(<script\b((?:[^>"']|"[^"]*"|'[^']*')*)>(.*?)</script\s*>)}{
        my ($attrs, $body) = ($2, $3);
        tag('page', "<script$attrs>");
        js_text('script', $body) unless $attrs =~ /\btype\s*=\s*["']?application\/ld\+json/i;
        ' ';
    }gise;
    $text =~ s{<style\b[^>]*>(.*?)</style\s*>}{ css_text('style', $1); ' ' }gise;
    tag('page', $1) while $text =~ /(<[a-zA-Z][\w:-]*(?:[^>"']|"[^"]*"|'[^']*')*>)/g;
}
