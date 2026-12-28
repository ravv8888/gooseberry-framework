namespace outer;
import gooseberry;
fn before(req: gooseberry::Req&, res: gooseberry::Res&) { res.header("X-Order", "outer"); }
