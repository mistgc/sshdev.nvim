# Rendered by scripts/create-tape.sh, then customized.
#
# The demo configures net_proxy from a buffer with :%lua, connects to the
# sandbox, and prints the tunnelled $HTTP_PROXY from a remote :terminal.
#
# The demo HOME has a ~/.ssh/config Host "sandbox" alias (and ssh/scp
# wrappers) so the buffer setup stays focused on net_proxy/download_mirror.

Output net-proxy.gif

Set Shell "bash"
Set FontFamily "JetBrains Mono"
Set FontSize 16
Set Width 1100
Set Height 650
Set Theme "Catppuccin Mocha"
Set Padding 20
Set Margin 20
Set MarginFill "#14121f"
Set BorderRadius 12
Set Framerate 25
Set PlaybackSpeed 2.0
Set WaitTimeout 45s
# TypingSpeed is scaled by PlaybackSpeed, so 150ms at 2.0x plays back as
# roughly 75ms per character.
Set TypingSpeed 150ms

Hide
Type "export HOME='/home/gc/.cache/sshdev-sandbox/home'"
Enter
Type "cd '/home/gc/.cache/sshdev-sandbox'"
Enter
Type "unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME"
Enter
Type "export PS1='$ '"
Enter
Type "clear"
Enter
Sleep 500ms
Show
Sleep 500ms

Type "nvim"
Enter
Sleep 2s

Type "i"
Type@40ms "-- net_proxy also covers remote plugin installs"
Enter
Type@40ms "require('sshdev').setup({"
Enter
Type@40ms "    net_proxy = 'http://127.0.0.1:7890',"
Enter
Type@40ms "})"
Escape
Sleep 1s

Type ":%lua"
Enter
Sleep 2s

Type ":SshDevConnect sandbox ~/proj/demo"
Enter
Wait+Screen /REMOTE/
Sleep 3s

Type ":term echo $HTTP_PROXY"
Enter
Sleep 2s
Wait+Screen /127\.0\.0\.1:[0-9]+/
Sleep 1s

Type ":lua SshdevDemoProxyNote()"
Enter
Sleep 3s
