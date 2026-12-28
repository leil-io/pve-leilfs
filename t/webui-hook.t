#!/usr/bin/perl

# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Leil Storage OÜ
#
# Tests scripts/webui-hook on copies of a page template. Runs anywhere.
# Set LEILFS_TEST_TEMPLATES to a list of further templates to test with,
# separated by ':', for example /usr/share/pve-manager/index.html.tpl.

use strict;
use warnings;

use FindBin;
use File::Temp qw(tempdir);
use Test::More;

my $hook = "$FindBin::Bin/../scripts/webui-hook";
my $tmp = tempdir('leilfs-hook-XXXXXX', TMPDIR => 1, CLEANUP => 1);

my $script = "$tmp/leilfs-storage.js";
my $tpl = "$tmp/index.html.tpl";

sub write_file {
    my ($file, $data) = @_;
    open(my $fh, '>', $file) or die "$file: $!";
    binmode($fh);
    print {$fh} $data;
    close($fh);
}

sub read_file {
    my ($file) = @_;
    open(my $fh, '<', $file) or die "$file: $!";
    binmode($fh);
    local $/ = undef;
    return <$fh>;
}

sub hook {
    my (@args) = @_;
    my $output = qx{perl "$hook" --template "$tpl" --script "$script" @args 2>&1};
    return ($? >> 8, $output);
}

# the three lines around the place of interest, as in the template of Proxmox VE 9
my $fixture = <<'EOF';
<!DOCTYPE html>
<html>
  <head>
    <title>[% nodename %] - Proxmox Virtual Environment</title>
    <script type="text/javascript" src="/proxmoxlib.js?ver=[% wtversion %]"></script>
    <script type="text/javascript" src="/pve2/js/pvemanagerlib.js?ver=[% version %]-[% manager_mtime %]"></script>
    <script type="text/javascript" src="/pve2/ext6/locale/locale-[% lang %].js?ver=7.0.0"></script>
    <script type="text/javascript">
    Ext.onReady(function() { Ext.create('PVE.StdWorkspace');});
    </script>
  </head>
  <body>
  </body>
</html>
EOF

my @templates = (['fixture', $fixture]);
push @templates, map { [$_, read_file($_)] } split(/:/, $ENV{LEILFS_TEST_TEMPLATES} // '');
push @templates, ['fixture with CRLF line ends', $fixture =~ s/\n/\r\n/gr];
push @templates, ['fixture of Proxmox VE 9.0', $fixture =~ s/-\[% manager_mtime %\]//r];

write_file($script, "// form\n");
my $mtime = (stat($script))[9];
my $line_re = qr{<script type="text/javascript" src="/pve2/js/leilfs-storage\.js\?ver=$mtime"></script>};

for my $template (@templates) {
    my ($name, $original) = $template->@*;
    my $eol = $original =~ m/\r\n/ ? "\r\n" : "\n";

    write_file($tpl, $original);
    chmod(0644, $tpl);

    my ($rc, $out) = hook('status');
    is($rc, 1, "$name: the line is not there at first");

    ($rc, $out) = hook('add');
    is($rc, 0, "$name: add") or diag($out);
    like($out, qr/added the line/, "$name: add says so");

    my $added = read_file($tpl);
    my @new = split(/(?<=\n)/, $added);
    my @old = split(/(?<=\n)/, $original);
    is(scalar(@new), scalar(@old) + 1, "$name: one line more");

    my ($index) = grep { $new[$_] =~ m/leilfs-storage\.js/ } 0 .. $#new;
    like($new[$index], qr{^\s+$line_re\Q$eol\E\z}, "$name: it is the line that loads the form");
    like($new[$index - 1], qr{src="/pve2/js/pvemanagerlib\.js}, "$name: right after pvemanagerlib.js");
    my ($indent) = $new[$index - 1] =~ m/^(\s*)/;
    like($new[$index], qr/^\Q$indent\E</, "$name: with the same indentation");

    splice(@new, $index, 1);
    is(join('', @new), $original, "$name: no other line has changed");
    is((stat($tpl))[2] & 07777, 0644, "$name: the file mode is kept");

    is((hook('status'))[0], 0, "$name: the line is there now");

    my $before = (stat($tpl))[1]; # a rewrite would give a new inode
    ($rc, $out) = hook('add');
    is($rc, 0, "$name: add again");
    is(read_file($tpl), $added, "$name: adding twice gives the line once");
    is((stat($tpl))[1], $before, "$name: and does not rewrite the file");

    # an update of pve-manager replaces the template
    write_file($tpl, $original);
    hook('add');
    is(read_file($tpl), $added, "$name: the line is added again after an update of pve-manager");

    # a new version of the form: the address in the line follows
    utime($mtime + 60, $mtime + 60, $script);
    hook('add');
    my $updated = read_file($tpl);
    is(scalar(() = $updated =~ m/leilfs-storage\.js/g), 1, "$name: still one line after the form changed");
    like($updated, qr/leilfs-storage\.js\?ver=${\ ($mtime + 60)}"/, "$name: with the new version");
    utime($mtime, $mtime, $script);

    ($rc, $out) = hook('remove');
    is($rc, 0, "$name: remove") or diag($out);
    is(read_file($tpl), $original, "$name: removal gives the original template, byte for byte");
    ($rc, $out) = hook('remove');
    is($rc, 0, "$name: remove again");
    is(read_file($tpl), $original, "$name: removing twice changes nothing");
}

# Lines that only look like ours are not ours
my $foreign = $fixture =~ s{(.*pvemanagerlib.*\n)}{$1    <script type="text/javascript" src="/pve2/js/leilfs-storage.js"></script><!-- keep -->\n    <script type="text/javascript" src="/pve2/js/other-leilfs-storage.js"></script>\n}r;
write_file($tpl, $foreign);
hook('remove');
is(read_file($tpl), $foreign, 'remove leaves lines alone that hold more than our script element');

# A template without the line of pvemanagerlib.js is not changed
my $strange = $fixture =~ s/.*pvemanagerlib.*\n//r;
write_file($tpl, $strange);
my ($rc, $out) = hook('add');
is($rc, 0, 'unknown template: no error, so that the installation of the package goes on');
like($out, qr/has no line that loads pvemanagerlib\.js/, 'unknown template: but a warning');
is(read_file($tpl), $strange, 'unknown template: not changed');

# No form, no line
write_file($tpl, $fixture);
unlink($script);
($rc, $out) = hook('add');
is($rc, 0, 'missing form: no error');
is(read_file($tpl), $fixture, 'missing form: template not changed');
write_file($script, "// form\n");

# No template (pve-manager not installed)
unlink($tpl);
($rc, $out) = hook('add');
is($rc, 0, 'missing template: no error');
ok(!-e $tpl, 'missing template: none created');
is((hook('remove'))[0], 0, 'missing template: remove is no error either');

is((hook('bogus'))[0] != 0, 1, 'unknown action is an error');

done_testing();
