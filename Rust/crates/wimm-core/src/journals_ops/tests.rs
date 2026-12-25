use super::*;

const NOTE: &str = "Wimm_2026-12-24_10-00-00_A1B2C3D4.md";

fn call(store: &Store, op: &str, request: Value) -> Result<Value, Fault> {
    let Value::Object(request) = request else { panic!("no object") };
    answer(store, op, request, Local::now())
}

#[test]
fn only_a_stated_false_lets_words_out() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path());
    for op in NOT_IN_PRIVATE {
        assert!(OPS.contains(&op));
        for request in [json!({}), json!({"private":true}), json!({"private":"false"})] {
            assert_eq!(call(&store, op, request), Err(Fault::PrivateMode), "{op}");
        }
    }
    assert_eq!(call(&store, "evening_sing", json!({})), Err(Fault::UnknownOp));
    for op in OPS {
        let unknown = json!({"private":false, "surprise":1});
        let expected = if NOT_IN_PRIVATE.contains(&op) { unknown } else { json!({"surprise":1}) };
        assert_eq!(call(&store, op, expected), Err(Fault::Invalid), "{op}");
    }
}

#[test]
fn versions_of_a_note_are_kept_and_told() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path());
    call(&store, "history_keep", json!({"file":NOTE, "text":"с телефона"})).unwrap();
    let early = json!({"file":NOTE, "previous":"раньше", "new":"было", "source":"manual"});
    call(&store, "history_record", early).unwrap();
    let recorded = json!({"file":NOTE, "previous":"было", "new":"стало", "source":"restored"});
    let told = call(&store, "history_record", recorded).unwrap();
    let texts: Vec<_> = told["versions"].as_array().unwrap().iter().map(|one| (one["text"].as_str().unwrap(), one["source"].as_str().unwrap())).collect();
    assert_eq!(texts, [("с телефона", "baseline"), ("раньше", "baseline"), ("было", "manual"), ("стало", "restored")]);
    assert_eq!(call(&store, "history_versions", json!({"file":NOTE})).unwrap(), told);
    let out = json!({"file":"../a.md", "text":"x"});
    assert_eq!(call(&store, "history_keep", out), Err(Fault::Invalid));
}
