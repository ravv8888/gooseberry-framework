namespace publish;

import gooseberry;

fn post(req: gooseberry::Req&, res: gooseberry::Res&) {
    let m = all_pb::Text { text: req.body, .. };
    gooseberry::publish_message("news", m);
}
fn get(req: gooseberry::Req&, res: gooseberry::Res&) { gooseberry::text(res, req.version); }
