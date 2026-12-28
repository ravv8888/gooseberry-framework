namespace count;
import gooseberry;
var n = 0;
fn post(req: gooseberry::Req&, res: gooseberry::Res&) { n++; res.text(str(n)); }
