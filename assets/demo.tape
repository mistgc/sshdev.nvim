# README demo recording for sshdev.nvim (https://github.com/charmbracelet/vhs).
#
# This tape was recorded against a local sshd sandbox:
#   * demo HOME        /tmp/sshdev-demo/home  (minimal config, plugin vendored)
#   * remote           tester@127.0.0.1:2222
#   * remote workspace ~/proj/demo            (src/app.py)
#   * a pre-started remote server with src/app.py open, so the first
#     connection attaches immediately. The tape edits and saves the file,
#     quits (session.vim is saved), then reconnects to show the restored
#     session.
#
# Run from assets/:
#   cd assets && vhs demo.tape
#
# Adjust the HOME, destination, and workspace below to record against your
# own sandbox.

Output demo.gif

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
Type "export HOME=/tmp/sshdev-demo/home"
Enter
Type "cd /tmp/sshdev-demo"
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

Type "nvim INTRO.md"
Enter
Sleep 2s

Type ":SshDevConnect sandbox ~/proj/demo"
Enter
Wait+Screen /REMOTE/
Sleep 2s

Type "Go# edited through sshdev.nvim"
Escape
Type ":w"
Enter
Sleep 2s

Type ":q"
Enter
Sleep 3s

Type "nvim INTRO.md"
Enter
Sleep 2s

Type ":SshDevConnect sandbox ~/proj/demo"
Enter
Wait+Screen /edited through sshdev\.nvim/
Sleep 4s
