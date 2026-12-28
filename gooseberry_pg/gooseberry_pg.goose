// PostgreSQL for gooseberry's database module.
//
//     db::connect(gooseberry_pg::driver(), "postgres://user:password@localhost/app");
//
// The URL is libpq's own and takes all its options, such as ?sslmode=verify-full.
namespace gooseberry_pg;

extern fn driver() -> u64 = "gooseberry_pg_driver";
