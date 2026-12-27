namespace middleware;

import gooseberry;

// Runs before every route. Leave with gooseberry::fail(401, "...") to refuse.
fn before(req: gooseberry::Req&, res: gooseberry::Res&) {
    res.header("X-Content-Type-Options", "nosniff");
}
