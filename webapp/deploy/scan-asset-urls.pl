#!/usr/bin/env perl
# Lists the URLs in the website's pages and stylesheets, for
# test-third-party-assets.sh. Core Perl only, so the deploy runner needs
# nothing else.
#
#   scan-asset-urls.pl remote FILE...
#     Every absolute URL ("https://host", "http://host", "//host") that is not
#     in a context that only names it: <a>/<area> href, <link> with a rel that
#     fetches nothing (canonical, alternate, ...), <meta> content, xmlns
#     declarations, alt/title/aria-* text, data-* attributes whose name does
#     not suggest a resource, the JSON-LD block, HTML comments, text between
#     tags, and stylesheet comments. Anything else may make a browser contact
#     another origin and is printed. Scripts are scanned too: HTML inside a
#     script's strings is checked like page markup, and a URL that begins a
#     JavaScript string or directly follows "=", "(", ",", "+", "[" or ":" is
#     printed, while one inside prose (after a space or ">") is taken as
#     displayed text.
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

sub attributes {
    my ($text) = @_;
    my @attrs;
    while ($text =~ /([^\s=\/>"']+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>"']+)))?/g) {
        push @attrs, [lc $1, $2 // $3 // $4 // ''];
    }
    return @attrs;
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
        next unless $v =~ $URL;
        next if ($name eq 'a' || $name eq 'area') && ($n eq 'href' || $n eq 'xlink:href');
        next if $name eq 'link' && $n eq 'href' && ($a{rel} // '') =~ $NONFETCH_REL;
        next if $name eq 'meta' && $n eq 'content';
        next if $n =~ /^xmlns(?::|$)/ || $n =~ /^(?:alt|title|placeholder|aria-[\w-]+)$/;
        next if $n =~ /^data-/ && $n !~ /(?:src|href|url|bg|background|poster|image|img)/;
        if ($n eq 'style') { css_text("$ctx:style", $v); next }
        if ($n =~ /^on/)   { js_text("$ctx:$n", $v); next }
        out("$ctx:$n", $1) while $v =~ /$URL/g;
    }
}

local $/;
for (@ARGV) {
    $file = $_;
    open my $fh, '<', $file or die "$file: $!\n";
    my $text = <$fh>;
    close $fh;

    if ($file =~ /\.css$/) { css_text('css', $text); next }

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
