on run argv
    set {actionName, homePath, linkScript} to argv
    set commandText to "/bin/bash -c " & quoted form of linkScript & " supalight " & quoted form of actionName & " " & quoted form of homePath & " /"
    try
        do shell script commandText with administrator privileges
    on error number -128
        return "System setup skipped."
    end try
end run
