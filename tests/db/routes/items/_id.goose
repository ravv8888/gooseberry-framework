namespace item;

import gooseberry;
import gooseberry.db;
import schema;

fn get(req: gooseberry::Req&, res: gooseberry::Res&) { res.json(schema::items.get(req.param_int("id"))); }
fn put(req: gooseberry::Req&, res: gooseberry::Res&) {
    let old = schema::items.get(req.param_int("id"));
    let new = items::from(req.body_json<items::Input>(), old.id, old.created_at);
    res.json(schema::items.update(new));
}
fn delete(req: gooseberry::Req&, res: gooseberry::Res&) { res.json(schema::items.delete(req.param_int("id"))); }
