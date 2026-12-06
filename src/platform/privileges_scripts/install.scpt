on run {daemon_file, agent_file, user}

  set prefs_dir to "/Users/" & user & "/Library/Preferences/com.mydesk.cc-remote/"
  set prefs_toml to quoted form of (prefs_dir & "CC-Remote.toml")
  set prefs2_toml to quoted form of (prefs_dir & "CC-Remote2.toml")

  set app_path to quoted form of "/Applications/CC-Remote.app"
  set protect_app to "test -d " & app_path & " && test ! -L " & app_path & " && /usr/sbin/chown -Rh root:wheel " & app_path & " && /usr/bin/find -P " & app_path & " '(' -type d -o -type f ')' -exec /bin/chmod -N {} + && /bin/chmod -R -P go-w " & app_path & " || exit 1;"

  set sh1 to protect_app & "echo " & quoted form of daemon_file & " > /Library/LaunchDaemons/com.mydesk.CC-Remote_service.plist && chown root:wheel /Library/LaunchDaemons/com.mydesk.CC-Remote_service.plist;"

  set sh2 to "echo " & quoted form of agent_file & " > /Library/LaunchAgents/com.mydesk.CC-Remote_server.plist && chown root:wheel /Library/LaunchAgents/com.mydesk.CC-Remote_server.plist;"

  set sh3 to "if [ ! -e /var/root/Library/Preferences/com.mydesk.cc-remote/CC-Remote.toml ] && [ ! -e /var/root/Library/Preferences/com.mydesk.mydesk/MyDesk.toml ] && [ -f " & prefs_toml & " ]; then umask 077; /bin/mkdir -p /var/root/Library/Preferences/com.mydesk.cc-remote || exit 1; if [ -f " & prefs2_toml & " ]; then /bin/cp " & prefs2_toml & " /var/root/Library/Preferences/com.mydesk.cc-remote/ || exit 1; fi; /bin/cp " & prefs_toml & " /var/root/Library/Preferences/com.mydesk.cc-remote/ || exit 1; fi;"

  set sh5 to "launchctl bootout system/com.mydesk.CC-Remote_service 2>/dev/null || launchctl unload -w /Library/LaunchDaemons/com.mydesk.CC-Remote_service.plist 2>/dev/null || true; launchctl bootstrap system /Library/LaunchDaemons/com.mydesk.CC-Remote_service.plist 2>/dev/null || launchctl load -w /Library/LaunchDaemons/com.mydesk.CC-Remote_service.plist;"

  set cleanup to "uid=$(/usr/bin/id -u " & quoted form of user & " 2>/dev/null) || uid=; " & "test -x /Applications/CC-Remote.app/Contents/MacOS/service || exit 1; /bin/launchctl bootout system/com.mydesk.MyDesk_service 2>/dev/null || true; [ -n \"$uid\" ] && { /bin/launchctl bootout \"gui/$uid\" /Library/LaunchAgents/com.mydesk.MyDesk_server.plist 2>/dev/null || /bin/launchctl bootout \"user/$uid\" /Library/LaunchAgents/com.mydesk.MyDesk_server.plist 2>/dev/null; } || /bin/launchctl unload -w /Library/LaunchAgents/com.mydesk.MyDesk_server.plist 2>/dev/null || true; /bin/rm -f /Library/LaunchDaemons/com.mydesk.MyDesk_service.plist /Library/LaunchAgents/com.mydesk.MyDesk_server.plist || exit 1; if [ -d /Applications/MyDesk.app ] && [ ! -L /Applications/MyDesk.app ] && [ \"$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' /Applications/MyDesk.app/Contents/Info.plist 2>/dev/null)\" = \"com.mydesk.mydesk\" ]; then /bin/rm -rf /Applications/MyDesk.app || exit 1; fi;"
  set sh to cleanup & sh1 & sh2 & sh3 & sh5

  do shell script sh with prompt "CC-Remote wants to install daemon and agent" with administrator privileges
end run
