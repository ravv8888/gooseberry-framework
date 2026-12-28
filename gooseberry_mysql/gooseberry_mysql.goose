// MySQL and MariaDB for gooseberry's database module.
//
//     db::connect(gooseberry_mysql::driver(), "mysql://user:password@localhost/app");
//
// mariadb:// means the same. Special characters in the parts are written %XX.
// Options, after a '?' and joined with '&':
//
//     tls=prefer       the default: TLS if the server has it, unverified
//     tls=verify       TLS, and the server's certificate must fit its name
//     tls=require      TLS, unverified
//     tls=off
//     ca=/path/ca.pem  whom to trust with tls=verify, if not the system's list
//     socket=/path     a Unix socket instead of host and port
namespace gooseberry_mysql;

extern fn driver() -> u64 = "gooseberry_mysql_driver";
