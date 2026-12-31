on run argv
    set {actionName, homePath, linkScript} to argv
    try
        if actionName is "offer" then
            activate
            display dialog "Install missing commands in /usr/local/bin and point /var/run/docker.sock at Supalight. This changes which engine other apps use. You can skip this and run supalight setup later." with title "Set up Supalight for other apps?" buttons {"Skip", "Install"} default button "Install" cancel button "Skip"
            set actionName to "install"
        end if
        set commandText to "/bin/bash -c " & quoted form of linkScript & " supalight " & quoted form of actionName & " " & quoted form of homePath & " /"
        do shell script commandText with administrator privileges
    on error number -128
        return "System setup skipped."
    end try
end run
