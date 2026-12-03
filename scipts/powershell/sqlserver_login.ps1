# 本地连接不能使用localhost, 连接工具无法解析
sqlcmd `
    -S "127.0.0.1,1522" `
    -d "ls-all-db" `
    -U "LS_ALL" `
    -P "hello00" `
    -N `
    -C `
    -b `
    -Q "SELECT @@SERVERNAME AS ServerName, DB_NAME() AS DatabaseName, SYSTEM_USER AS LoginName;"