namespace admin;
import gooseberry;
fn get(req: gooseberry::Req&, res: gooseberry::Res&) { res.text("secret"); }
