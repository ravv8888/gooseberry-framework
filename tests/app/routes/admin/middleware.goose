namespace inner;
import gooseberry;
fn before(req: gooseberry::Req&, res: gooseberry::Res&) {
    res.header("X-Order", "inner");
    if req.header("authorization") == "" { gooseberry::fail(401, "who are you?"); }
    if req.method == "OPTIONS" { res.no_content(); gooseberry::halt(); }
}
