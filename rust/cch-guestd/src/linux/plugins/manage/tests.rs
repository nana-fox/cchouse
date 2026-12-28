use super::*;

fn reply(seq: u64) -> Value {
    json!({"seq":seq, "ok":true, "body":{
        "revision":"0".repeat(32), "models":"unknown", "complete":false, "total":1,
        "providers":[{"id":"a".repeat(32),"name":"Claude Code","source":"discovered",
                      "kind":"subscription","model_count":null,"enabled":true}]
    }})
}

#[test]
fn closed_frames_only() {
    let valid = reply(1);
    assert!(decode(valid.to_string().as_bytes()).is_some());
    for (key, value) in [
        ("name", json!("user@example.invalid")),
        ("name", json!("Anthropic 01")),
        ("name", json!("sk-test-hidden")),
        ("id", json!("private-host")),
        ("model_count", json!(false)),
        ("model_count", json!(-1)),
        ("enabled", json!(1)),
        ("kind", json!("login")),
        ("source", json!("email")),
        ("secret", json!("hidden")),
    ] {
        let mut invalid = valid.clone();
        invalid["body"]["providers"][0][key] = value;
        assert!(decode(invalid.to_string().as_bytes()).is_none());
    }
    for bad in [
        valid.to_string().replace("\"total\":1", "\"total\":2"),
        valid
            .to_string()
            .replace("\"seq\":1", "\"seq\":1,\"seq\":1"),
        valid.to_string().replace("\"model_count\":null,", ""),
        valid
            .to_string()
            .replace("\"enabled\":true", "\"enabled\":false,\"enabled\":true"),
        valid
            .to_string()
            .replace("\"complete\":false", "\"complete\":0"),
        r#"{"seq":1,"ok":false,"code":"sk-test-hidden"}"#.to_owned(),
    ] {
        assert!(decode(bad.as_bytes()).is_none());
    }
}

#[tokio::test]
async fn fake_plugin_answers_both_actions_and_storage_errors() {
    let (host, peer) = UnixStream::pair().unwrap();
    let channel = Channel::new(host);
    let plugin = tokio::spawn(async move {
        let mut peer = BufReader::new(peer);
        for (seq, action) in [(1, "inspect"), (2, "recheck"), (3, "inspect")] {
            let mut bytes = vec![];
            assert!(read_line(&mut peer, &mut bytes, 16383).await.unwrap());
            let request: Value = serde_json::from_slice(&bytes).unwrap();
            assert_eq!(request, json!({"seq":seq,"action":action,"body":{}}));
            let result = if seq == 3 {
                json!({"seq":seq,"ok":false,"code":"storage"})
            } else {
                reply(seq)
            };
            peer.get_mut()
                .write_all(&line(&result, 65535).unwrap())
                .await
                .unwrap();
        }
    });
    for action in [Action::Inspect, Action::Recheck] {
        let body = channel
            .query(action, Duration::from_secs(1), || true)
            .await
            .unwrap();
        assert_eq!(body, reply(1)["body"]);
    }
    assert_eq!(
        channel
            .query(Action::Inspect, Duration::from_secs(1), || true)
            .await,
        Err("storage")
    );
    plugin.await.unwrap();
}

#[tokio::test]
async fn timeout_discards_one_late_reply_but_retires_a_partial_stream() {
    let (host, mut peer) = UnixStream::pair().unwrap();
    let channel = Channel::new(host);
    let short = Duration::from_millis(25);
    assert!(
        channel
            .query(Action::Recheck, short, || true)
            .await
            .is_err()
    );
    peer.write_all(&line(&reply(1), 65535).unwrap())
        .await
        .unwrap();
    let mut second = reply(2);
    second["body"]["complete"] = json!(true);
    peer.write_all(&line(&second, 65535).unwrap())
        .await
        .unwrap();
    let result = channel
        .query(Action::Inspect, short, || true)
        .await
        .unwrap();
    assert_eq!(result["complete"], true);
    peer.write_all(b"{").await.unwrap();
    assert!(
        channel
            .query(Action::Inspect, short, || true)
            .await
            .is_err()
    );
    assert!(channel.io.lock().await.is_none());
}

#[tokio::test]
async fn eof_oversized_unknown_and_malformed_frames_retire_only_management() {
    for bytes in [
        vec![],
        vec![b'a'; 65536],
        line(&reply(2), 65535).unwrap(),
        b"{bad}\n".to_vec(),
    ] {
        let (host, mut peer) = UnixStream::pair().unwrap();
        let channel = Channel::new(host);
        let plugin = tokio::spawn(async move {
            let _ = peer.write_all(&bytes).await;
            let _ = peer.shutdown().await;
            let _ = read_line(&mut BufReader::new(peer), &mut Vec::new(), 16383).await;
        });
        assert!(
            channel
                .query(Action::Inspect, Duration::from_secs(1), || true)
                .await
                .is_err()
        );
        assert!(channel.io.lock().await.is_none());
        plugin.await.unwrap();
    }
}

#[tokio::test]
async fn probe_and_legacy_artifacts_have_no_private_channel() {
    for args in [
        vec![],
        vec!["cch-plugin".into()],
        vec!["--cch-manage-v10".into()],
    ] {
        let (host, plugin) = Channel::open(&args);
        assert!(host.is_none() && plugin.is_none());
    }
    let (host, plugin) = Channel::open(&["cch-plugin".into(), "--cch-manage-v1".into()]);
    assert!(host.is_some() && plugin.is_some());
}

#[tokio::test]
async fn overlapping_queries_are_rejected_without_waiting_for_the_channel() {
    let (host, peer) = UnixStream::pair().unwrap();
    let channel = Arc::new(Channel::new(host));
    let mut peer = BufReader::new(peer);
    let mut bytes = Vec::new();
    let query = |action| {
        let channel = channel.clone();
        tokio::spawn(async move { channel.query(action, Duration::from_secs(2), || true).await })
    };
    let first = query(Action::Recheck);
    assert!(read_line(&mut peer, &mut bytes, 16383).await.unwrap());
    for _ in 0..16 {
        let second = query(Action::Inspect);
        let rejected = tokio::time::timeout(Duration::from_millis(250), second)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(rejected, Err(FAILED));
    }
    assert!(
        tokio::time::timeout(
            Duration::from_millis(35),
            read_line(&mut peer, &mut bytes, 16383)
        )
        .await
        .is_err()
    );
    channel.invalidate(true);
    assert!(first.await.unwrap().is_err());
    assert!(!read_line(&mut peer, &mut bytes, 16383).await.unwrap());
}

#[tokio::test]
async fn reconnect_drops_previous_complete_response_and_checks_admission_at_send() {
    let (host, peer) = UnixStream::pair().unwrap();
    let channel = Arc::new(Channel::new(host));
    let mut peer = BufReader::new(peer);
    let mut bytes = Vec::new();
    let first = channel.clone();
    let request = tokio::spawn(async move {
        first
            .query(Action::Inspect, Duration::from_secs(2), || true)
            .await
    });
    assert!(read_line(&mut peer, &mut bytes, 16383).await.unwrap());
    request.abort();
    assert!(request.await.unwrap_err().is_cancelled());
    let budget = Duration::from_secs(1);
    assert!(
        channel
            .query(Action::Inspect, budget, || false)
            .await
            .is_err()
    );
    let plugin = async {
        assert!(read_line(&mut peer, &mut bytes, 16383).await.unwrap());
        let request: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(request, json!({"action":"recheck","seq":2,"body":{}}));
        peer.get_mut()
            .write_all(&line(&reply(1), 65535).unwrap())
            .await
            .unwrap();
        let next = json!({"seq":2,"ok":false,"code":"storage"});
        peer.get_mut()
            .write_all(&line(&next, 65535).unwrap())
            .await
            .unwrap();
    };
    let (result, ()) = tokio::join!(channel.query(Action::Recheck, budget, || true), plugin);
    assert_eq!(result, Err("storage"));
}

#[tokio::test]
async fn temporary_revocation_releases_the_slot_and_discards_the_old_reply() {
    let (host, peer) = UnixStream::pair().unwrap();
    let channel = Arc::new(Channel::new(host));
    let mut peer = BufReader::new(peer);
    let mut bytes = Vec::new();
    let active = channel.clone();
    let first = tokio::spawn(async move {
        active
            .query(Action::Recheck, Duration::from_secs(10), || true)
            .await
    });
    assert!(read_line(&mut peer, &mut bytes, 16383).await.unwrap());
    channel.invalidate(false);
    let cancelled = tokio::time::timeout(Duration::from_millis(500), first)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(cancelled, Err(FAILED));
    let plugin = async {
        assert!(read_line(&mut peer, &mut bytes, 16383).await.unwrap());
        for seq in [1, 2] {
            peer.get_mut()
                .write_all(&line(&reply(seq), 65535).unwrap())
                .await
                .unwrap();
        }
    };
    let (result, ()) = tokio::join!(
        channel.query(Action::Recheck, Duration::from_secs(1), || true),
        plugin
    );
    assert!(result.is_ok());
    assert_eq!(channel.io.lock().await.as_ref().unwrap().received, 2);
}
