namespace announce;
import gooseberry;
fn post(req: gooseberry::Req&, res: gooseberry::Res&) {
    gooseberry::publish(req.query("to", "everyone"), req.body);
    res.no_content();
}
