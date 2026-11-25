//! Regression tests for workspace I/O tools staying sidecar-free for read-only operations.

use super::*;

fn registry_for_read_tests(root: &Path) -> ToolRegistry {
    ToolRegistry::new_with_bridge_handle(
        BridgeHandle::lazy_for_workspace(root.to_path_buf()),
        root.to_path_buf(),
        WorkerRegistry::new(Vec::new()).unwrap(),
        PermissionBroker::default(),
    )
    .unwrap()
}

#[test]
fn read_line_count_and_continuation_are_distinct_from_earlier_unread_gaps() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let text = (1..=12)
        .map(|line| format!("line {line}\n"))
        .collect::<String>();
    fs::write(root.join("lines.txt"), &text).unwrap();
    let mut registry = registry_for_read_tests(&root);
    let read = |registry: &mut ToolRegistry, arguments: Value| -> Value {
        serde_json::from_str(&registry.read_file(arguments.as_object().unwrap()).unwrap()).unwrap()
    };
    let middle = read(
        &mut registry,
        json!({"path":"lines.txt","startLine":6,"lineCount":2}),
    );
    assert_eq!(middle["startLine"], 6);
    assert_eq!(middle["endLine"], 7);
    assert_eq!(middle["nextStartLine"], 8);
    assert_eq!(middle["firstUnreadLine"], 1);
    let beginning = read(
        &mut registry,
        json!({"path":"lines.txt","startLine":1,"endLine":5}),
    );
    assert_eq!(beginning["nextStartLine"], 6);
    assert_eq!(beginning["firstUnreadLine"], 8);
    let end = read(
        &mut registry,
        json!({"path":"lines.txt","startLine":8,"lineCount":100}),
    );
    assert_eq!(end["endLine"], 12);
    assert!(end["nextStartLine"].is_null());
    assert!(end["firstUnreadLine"].is_null());
    assert_eq!(end["fileFullyRead"], true);

    fs::write(
        root.join("lines.txt"),
        text.replace("line 6\n", "updated 6\n"),
    )
    .unwrap();
    let fresh = read(
        &mut registry,
        json!({"path":"lines.txt","startLine":6,"lineCount":1,"refresh":false}),
    );
    assert!(fresh["lines"].as_str().unwrap().contains("updated 6"));
    assert_eq!(fresh["firstUnreadLine"], 1);
    assert_eq!(fresh["nextStartLine"], 7);
    assert_ne!(fresh["snapshot"], middle["snapshot"]);
}

#[test]
fn read_rejects_ambiguous_bounds_and_mixed_batch_shapes() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    fs::write(root.join("lines.txt"), "one\ntwo\nthree\n").unwrap();
    let mut registry = registry_for_read_tests(&root);
    for arguments in [
        json!({"path":"lines.txt","startLine":3,"endLine":1}),
        json!({"path":"lines.txt","lineCount":0}),
        json!({"path":"lines.txt","lineCount":-1}),
        json!({"path":"lines.txt","lineCount":1.5}),
        json!({"path":"lines.txt","lineCount":"2"}),
        json!({"path":"lines.txt","startLine":0}),
        json!({"path":"lines.txt","endLine":0}),
        json!({"path":"lines.txt","endLine":2,"lineCount":2}),
        json!({"path":"lines.txt","startLine":usize::MAX,"lineCount":2}),
        json!({"path":"lines.txt","refresh":"yes"}),
        json!({"path":"lines.txt","requests":[]}),
        json!({"path":"","requests":[{"path":"lines.txt"}]}),
        json!({"startLine":1,"requests":[{"path":"lines.txt"}]}),
        json!({"lineCount":1,"requests":[{"path":"lines.txt"}]}),
        json!({"refresh":false,"requests":[{"path":"lines.txt"}]}),
    ] {
        assert!(
            registry.read_file(arguments.as_object().unwrap()).is_err(),
            "{arguments}"
        );
    }
    let batch: Value = serde_json::from_str(
        &registry
            .read_file(
                json!({"requests":[
                    {"path":"lines.txt","startLine":2,"lineCount":2},
                    {"path":"lines.txt","startLine":3,"endLine":1},
                    {"requests":[{"path":"lines.txt"}]}
                ]})
                .as_object()
                .unwrap(),
            )
            .unwrap(),
    )
    .unwrap();
    assert_eq!(batch[0]["endLine"], 3);
    assert!(batch[1]["error"].as_str().unwrap().contains("endLine"));
    assert!(
        batch[2]["error"]
            .as_str()
            .unwrap()
            .contains("nested batches")
    );
}

#[test]
fn externalized_read_credits_only_complete_preview_lines_and_updates_continuation() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    fs::write(
        root.join("large.txt"),
        format!("{}\n", "x".repeat(512)).repeat(100),
    )
    .unwrap();
    fs::write(root.join("giant.txt"), format!("{}\n", "x".repeat(20_000))).unwrap();
    let mut registry = registry_for_read_tests(&root);
    let value: Value = serde_json::from_str(
        &registry
            .read_file(
                json!({"path":"large.txt","startLine":6,"lineCount":70})
                    .as_object()
                    .unwrap(),
            )
            .unwrap(),
    )
    .unwrap();
    assert_eq!(value["externalized"], true);
    assert_eq!(value["endLine"], 12);
    assert_eq!(value["nextStartLine"], 13);
    assert_eq!(value["firstUnreadLine"], 1);
    assert_eq!(value["fileFullyRead"], false);
    assert_eq!(
        registry.evidence.edit_read_coverage["large.txt"].ranges,
        vec![(6, 12)]
    );

    let value: Value = serde_json::from_str(
        &registry
            .read_file(
                json!({"path":"giant.txt","lineCount":1})
                    .as_object()
                    .unwrap(),
            )
            .unwrap(),
    )
    .unwrap();
    assert_eq!(value["externalized"], true);
    assert_eq!(value["endLine"], 0);
    assert_eq!(value["nextStartLine"], 1);
    assert_eq!(value["firstUnreadLine"], 1);
    assert_eq!(value["fileFullyRead"], false);
    assert!(
        !registry
            .evidence
            .edit_read_coverage
            .contains_key("giant.txt")
    );
}

#[test]
fn active_sessions_can_edit_the_same_file_without_finishing_their_tasks() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    fs::write(root.join("shared.txt"), "one\ntwo\n").unwrap();
    // Exercise the sandboxed policy; unrestricted writes retain the same
    // stale-read protection independently of their permission settings.
    sandboxed(&root);
    let registry = || {
        ToolRegistry::new_with_bridge_handle(
            BridgeHandle::lazy_for_workspace(root.clone()),
            root.clone(),
            WorkerRegistry::new(Vec::new()).unwrap(),
            PermissionBroker::default(),
        )
        .unwrap()
    };
    let mut first = registry();
    let mut second = registry();
    first.begin_task("task-a");
    second.begin_task("task-b");
    let read = json!({"path":"shared.txt","startLine":1,"endLine":2});
    first.read_file(read.as_object().unwrap()).unwrap();
    second.read_file(read.as_object().unwrap()).unwrap();
    let change = |line, text| {
        json!({
            "diagnostics": false,
            "changes": [{"path":"shared.txt", "edits":[{
                "kind":"replace", "range":{"start":line,"end":line}, "text":text
            }]}]
        })
    };
    first
        .apply_file_edits(&change(1, "ONE"), &AtomicBool::new(false))
        .unwrap();
    // Another session's old local read must not silently overwrite live edits.
    let stale = second
        .apply_file_edits(&change(1, "obsolete"), &AtomicBool::new(false))
        .unwrap_err();
    assert!(
        stale.to_string().contains("changed after it was read"),
        "{stale}"
    );
    second.read_file(read.as_object().unwrap()).unwrap();
    second
        .apply_file_edits(&change(2, "TWO"), &AtomicBool::new(false))
        .unwrap();
    first.read_file(read.as_object().unwrap()).unwrap();
    first
        .apply_file_edits(&change(1, "FINAL"), &AtomicBool::new(false))
        .unwrap();
    assert_eq!(
        fs::read_to_string(root.join("shared.txt")).unwrap(),
        "FINAL\nTWO\n"
    );
    first.finish_task("task-a");
    second.finish_task("task-b");
}

#[test]
fn read_only_workspace_tools_do_not_start_sidecars() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    fs::create_dir_all(root.join("src")).unwrap();
    fs::create_dir_all(root.join("node_modules/pkg")).unwrap();
    fs::write(root.join("src/example.rs"), "hello world\nsecond line\n").unwrap();
    fs::write(root.join("node_modules/pkg/hidden.js"), "hello hidden\n").unwrap();

    let workers = WorkerRegistry::new(Vec::new()).unwrap();
    let mut registry = ToolRegistry::new_with_bridge_handle(
        BridgeHandle::lazy_for_workspace(root.clone()),
        root,
        workers,
        PermissionBroker::default(),
    )
    .unwrap();

    let read = json!({"path":"src/example.rs","startLine":1,"endLine":1});
    let read = registry.read_file(read.as_object().unwrap()).unwrap();
    assert!(read.contains("hello world"), "{read}");
    assert!(!registry.bridge.is_started());
    assert!(!registry.is_edit_started());

    let list = json!({"path":".","maxDepth":3,"maxResults":100});
    let list = registry.list_files(list.as_object().unwrap()).unwrap();
    assert!(list.contains("src/example.rs"), "{list}");
    assert!(!list.contains("node_modules"), "{list}");
    assert!(!registry.bridge.is_started());
    assert!(!registry.is_edit_started());

    let search = json!({"path":".","query":"hel.o world","regex":true});
    let search = registry
        .search_workspace(search.as_object().unwrap())
        .unwrap();
    assert!(search.contains("src/example.rs"), "{search}");
    assert!(!search.contains("hidden.js"), "{search}");
    assert!(!registry.bridge.is_started());
    assert!(!registry.is_edit_started());

    let generated = json!({"path":"node_modules"});
    assert!(registry.list_files(generated.as_object().unwrap()).is_err());
}

#[test]
fn shell_directory_persists_between_commands_within_context() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    fs::create_dir(root.join("sub")).unwrap();
    let store = crate::harness::sandbox::SandboxStore::new(&root).unwrap();
    let mut policy = store.load().unwrap();
    policy.workspace_read = crate::harness::sandbox::WorkspaceRead::All;
    store.save(&policy).unwrap();
    let mut registry = ToolRegistry::new_with_bridge_handle(
        BridgeHandle::lazy_for_workspace(root.clone()),
        root.clone(),
        WorkerRegistry::new(Vec::new()).unwrap(),
        PermissionBroker::default(),
    )
    .unwrap();
    let cancel = AtomicBool::new(false);
    let mut run = |command: &str| {
        let args = json!({ "command": command, "mode": "direct" });
        registry
            .run_shell_tool(args.as_object().unwrap(), "", &cancel)
            .unwrap()
    };

    let moved = run("cd sub");
    assert!(moved.contains("shellCwd"), "{moved}");
    let inside = run("pwd -P");
    let value: Value = serde_json::from_str(&inside).unwrap();
    assert_eq!(
        value["stdout"].as_str().unwrap().trim(),
        root.join("sub").display().to_string(),
        "tool result: {inside}"
    );
    assert!(!inside.contains("__YEET_SHELL_CWD__"), "{inside}");

    // Leaving the context roots does not persist.
    run("cd /");
    let reset = run("pwd -P");
    let value: Value = serde_json::from_str(&reset).unwrap();
    assert_eq!(
        value["stdout"].as_str().unwrap().trim(),
        root.display().to_string()
    );
}

#[test]
fn long_foreground_command_hands_off_instead_of_dying() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let mut registry = ToolRegistry::new_with_bridge_handle(
        BridgeHandle::lazy_for_workspace(root.clone()),
        root,
        WorkerRegistry::new(Vec::new()).unwrap(),
        PermissionBroker::default(),
    )
    .unwrap();
    // A hard execution deadline must not extend the foreground yield window.
    let args = json!({ "command": "sleep 30", "yieldSeconds": 1, "timeoutSeconds": 20 });
    let value: Value = serde_json::from_str(
        &registry
            .run_shell_tool(args.as_object().unwrap(), "", &AtomicBool::new(false))
            .unwrap(),
    )
    .unwrap();
    assert_eq!(value["status"], json!("running"), "{value}");
    assert_eq!(value["outputHandedOff"], json!(true));
    let job_id = value["jobId"].as_str().unwrap();

    let stop = json!({ "action": "stop", "jobId": job_id });
    registry
        .shell_job_tool(stop.as_object().unwrap(), &AtomicBool::new(false))
        .unwrap();
    let wait = json!({ "action": "wait", "jobId": job_id });
    let value: Value = serde_json::from_str(
        &registry
            .shell_job_tool(wait.as_object().unwrap(), &AtomicBool::new(false))
            .unwrap(),
    )
    .unwrap();
    assert_eq!(value["status"], json!("cancelled"), "{value}");
}

#[cfg(unix)]
#[test]
fn shell_job_tool_controls_pty() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let mut registry = ToolRegistry::new_with_bridge_handle(
        BridgeHandle::lazy_for_workspace(root.clone()),
        root,
        WorkerRegistry::new(Vec::new()).unwrap(),
        PermissionBroker::default(),
    )
    .unwrap();
    let cancel = AtomicBool::new(false);
    let args = json!({"command":"stty -echo; printf ready; read line; stty size; printf 'got:%s\\n' \"$line\"; sleep 30", "pty":true, "background":true});
    let result: Value = serde_json::from_str(
        &registry
            .run_shell_tool(args.as_object().unwrap(), "", &cancel)
            .unwrap(),
    )
    .unwrap();
    let id = result["jobId"].as_str().unwrap();
    let started = std::time::Instant::now();
    loop {
        let output = json!({"action":"output", "jobId":id, "offset":0, "format":"events"});
        let page: Value = serde_json::from_str(
            &registry
                .shell_job_tool(output.as_object().unwrap(), &cancel)
                .unwrap(),
        )
        .unwrap();
        if !page["events"].as_array().unwrap().is_empty() {
            break;
        }
        assert!(
            started.elapsed() < std::time::Duration::from_secs(5),
            "PTY never became ready"
        );
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    for request in [
        json!({"action":"resize", "jobId":id, "rows":41, "cols":99}),
        json!({"action":"input", "jobId":id, "data":"hello\n"}),
    ] {
        registry
            .shell_job_tool(request.as_object().unwrap(), &cancel)
            .unwrap();
    }
    loop {
        let check = json!({"action":"check", "jobId":id});
        let state: Value = serde_json::from_str(
            &registry
                .shell_job_tool(check.as_object().unwrap(), &cancel)
                .unwrap(),
        )
        .unwrap();
        if state["progress"]["stdoutTail"]
            .as_str()
            .unwrap_or_default()
            .contains("got:hello")
        {
            break;
        }
        assert!(
            started.elapsed() < std::time::Duration::from_secs(5),
            "input was not received: {state}"
        );
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    let interrupt = json!({"action":"interrupt", "jobId":id});
    registry
        .shell_job_tool(interrupt.as_object().unwrap(), &cancel)
        .unwrap();
    let wait = json!({"action":"wait", "jobId":id});
    let result: Value = serde_json::from_str(
        &registry
            .shell_job_tool(wait.as_object().unwrap(), &cancel)
            .unwrap(),
    )
    .unwrap();
    assert_ne!(result["status"], "running");
    let stdout = result["stdout"].as_str().unwrap_or_default();
    assert!(
        stdout.contains("41 99") && stdout.contains("got:hello"),
        "{result}"
    );
    assert!(!stdout.contains("Operation not permitted"), "{result}");

    // The local frontend can rebind one registry to another session. A clone
    // already held by the frontend must no longer resolve the old job ID.
    let access = registry.shell_job_access();
    let store = SessionStore::new(directory.path());
    registry.set_session_runtime(store.clone(), Some("first".into()));
    assert!(access.execute(id, "output", 0, "", 0, 0).is_ok());
    registry.set_session_runtime(store, Some("second".into()));
    assert!(access.execute(id, "output", 0, "", 0, 0).is_err());
}

#[test]
fn complete_actor_output_is_not_marked_truncated() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let mut registry = ToolRegistry::new_with_bridge_handle(
        BridgeHandle::lazy_for_workspace(root.clone()),
        root,
        WorkerRegistry::new(Vec::new()).unwrap(),
        PermissionBroker::default(),
    )
    .unwrap();
    let args = json!({ "command": "echo hi", "mode": "actor" });
    let result = registry
        .run_shell_tool(args.as_object().unwrap(), "", &AtomicBool::new(false))
        .unwrap();
    let value: Value = serde_json::from_str(&result).unwrap();
    assert_eq!(value["stdout"], "hi\n");
    assert_eq!(value["stdoutTruncated"], false);
}

#[test]
fn large_shell_output_keeps_real_head_and_tail() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let mut registry = ToolRegistry::new_with_bridge_handle(
        BridgeHandle::lazy_for_workspace(root.clone()),
        root,
        WorkerRegistry::new(Vec::new()).unwrap(),
        PermissionBroker::default(),
    )
    .unwrap();
    for mode in ["direct", "actor"] {
        let args = json!({ "command": "seq 1 20000", "mode": mode });
        let result = registry
            .run_shell_tool(args.as_object().unwrap(), "", &AtomicBool::new(false))
            .unwrap();
        let value: Value = serde_json::from_str(&result).unwrap();
        let stdout = value["stdout"].as_str().unwrap();
        assert!(stdout.starts_with("1\n2\n"), "{mode}: {stdout:.80}");
        assert!(stdout.ends_with("19999\n20000\n"), "{mode}");
        assert!(stdout.contains("bytes omitted"), "{mode}");
        assert!(value["artifactId"].is_string(), "{mode}");
        assert_eq!(value["stdoutBytes"], json!(108894), "{mode}");
        assert_eq!(value["outputWindowed"], json!(true), "{mode}");
        let truncated = value["stdoutTruncated"].as_bool().unwrap();
        assert_eq!(value["artifactComplete"], json!(true), "{mode}");
        let id = value["artifactId"].as_str().unwrap();
        let middle = registry
            .artifacts
            .read_page(id, Some(10000), Some(10002), 0, 8192)
            .unwrap();
        assert_eq!(middle, "10000\n10001\n10002");
        let transcript = fs::read_to_string(registry.artifacts.path(id)).unwrap();
        assert_eq!(transcript.len(), 108894);
        assert!(!transcript.contains("__YEET_SHELL_CWD__"));
        if mode == "direct" {
            assert!(
                truncated,
                "capture loss must not be hidden behind an artifact"
            );
        }
    }
}

#[test]
fn text_replacements_and_patches_edit_files_without_line_numbers() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    fs::write(
        root.join("lib.rs"),
        "fn a() {\n    let x = 1;\n}\n\nfn b() {\n    let x = 1;\n}\n",
    )
    .unwrap();
    fs::write(root.join("old.txt"), "gone\n").unwrap();
    let mut registry = ToolRegistry::new_with_bridge_handle(
        BridgeHandle::lazy_for_workspace(root.clone()),
        root.clone(),
        WorkerRegistry::new(Vec::new()).unwrap(),
        PermissionBroker::default(),
    )
    .unwrap();
    registry.begin_task("task");
    let read = |registry: &mut ToolRegistry, path: &str| {
        let request = json!({"path": path});
        registry.read_file(request.as_object().unwrap()).unwrap();
    };
    read(&mut registry, "lib.rs");
    let replace = |old: &str, new: &str| {
        json!({"diagnostics": false, "changes": [{"path": "lib.rs", "edits": [
            {"kind": "replaceText", "oldText": old, "newText": new}
        ]}]})
    };
    let ambiguous = registry
        .apply_file_edits(
            &replace("let x = 1;", "let x = 2;"),
            &AtomicBool::new(false),
        )
        .unwrap_err();
    assert!(
        ambiguous.to_string().contains("matches 2 places"),
        "{ambiguous}"
    );
    registry
        .apply_file_edits(
            &replace("fn a() {\n    let x = 1;", "fn a() {\n    let x = 2;"),
            &AtomicBool::new(false),
        )
        .unwrap();

    read(&mut registry, "lib.rs");
    read(&mut registry, "old.txt");
    let patch = "*** Begin Patch\n*** Update File: lib.rs\n@@ fn b() {\n-    let x = 1;\n+    let y = 3;\n+    let z = 4;\n }\n*** Add File: new.txt\n+hello\n*** Delete File: old.txt\n*** End Patch\n";
    registry
        .apply_file_edits(
            &json!({"diagnostics": false, "patch": patch}),
            &AtomicBool::new(false),
        )
        .unwrap();
    assert_eq!(
        fs::read_to_string(root.join("lib.rs")).unwrap(),
        "fn a() {\n    let x = 2;\n}\n\nfn b() {\n    let y = 3;\n    let z = 4;\n}\n"
    );
    assert_eq!(fs::read_to_string(root.join("new.txt")).unwrap(), "hello\n");
    assert!(!root.join("old.txt").exists());
    registry.finish_task("task");
}

#[test]
fn replace_text_tolerates_whitespace_drift_only_when_unique() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    fs::write(
        root.join("lib.rs"),
        "mod m {\n    fn a() {\n        one();\n    }\n    fn b() {\n        two();   \n    }\n}\n",
    )
    .unwrap();
    let mut registry = ToolRegistry::new_with_bridge_handle(
        BridgeHandle::lazy_for_workspace(root.clone()),
        root.clone(),
        WorkerRegistry::new(Vec::new()).unwrap(),
        PermissionBroker::default(),
    )
    .unwrap();
    registry.begin_task("task");
    let mut apply = |old: &str, new: &str| {
        let read = json!({"path": "lib.rs"});
        registry.read_file(read.as_object().unwrap()).unwrap();
        registry.apply_file_edits(
            &json!({"diagnostics": false, "changes": [{"path": "lib.rs", "edits": [
                {"kind": "replaceText", "oldText": old, "newText": new, "matchPolicy":"relaxed"}
            ]}]}),
            &AtomicBool::new(false),
        )
    };
    // Wrong indentation and missing trailing spaces still match one place,
    // and the replacement keeps the file's indentation.
    apply("fn a() {\n    one();\n}\n", "fn a() {\n    uno();\n}\n").unwrap();
    apply("two();", "dos();").unwrap();
    let ambiguous = apply("\t}\n", "}\n").unwrap_err().to_string();
    assert!(
        ambiguous.contains("ignoring whitespace it matches"),
        "{ambiguous}"
    );
    let missing = apply("fn c() {", "fn d() {").unwrap_err().to_string();
    assert!(missing.contains("Closest lines:"), "{missing}");
    assert_eq!(
        fs::read_to_string(root.join("lib.rs")).unwrap(),
        "mod m {\n    fn a() {\n        uno();\n    }\n    fn b() {\n        dos();   \n    }\n}\n"
    );
    registry.finish_task("task");
}

#[test]
fn edits_chain_without_rereads_until_the_file_changes_elsewhere() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    fs::write(root.join("a.txt"), "one\ntwo\nthree\n").unwrap();
    // Chained edits keep valid coverage; external changes invalidate the
    // snapshot regardless of the workspace's permission settings.
    sandboxed(&root);
    let mut registry = ToolRegistry::new_with_bridge_handle(
        BridgeHandle::lazy_for_workspace(root.clone()),
        root.clone(),
        WorkerRegistry::new(Vec::new()).unwrap(),
        PermissionBroker::default(),
    )
    .unwrap();
    registry.begin_task("task");
    let read = json!({"path": "a.txt"});
    registry.read_file(read.as_object().unwrap()).unwrap();
    let replace = |old: &str, new: &str| {
        json!({"diagnostics": false, "changes": [{"path": "a.txt", "edits": [
            {"kind": "replaceText", "oldText": old, "newText": new}
        ]}]})
    };
    registry
        .apply_file_edits(&replace("one", "ONE"), &AtomicBool::new(false))
        .unwrap();
    // Our own edit and an unknown-scope shell mutation keep the snapshot.
    registry.invalidate_workspace_cache();
    registry
        .apply_file_edits(&replace("two", "TWO"), &AtomicBool::new(false))
        .unwrap();
    assert_eq!(
        fs::read_to_string(root.join("a.txt")).unwrap(),
        "ONE\nTWO\nthree\n"
    );

    fs::write(root.join("a.txt"), "ONE\nTWO\nchanged\n").unwrap();
    registry.invalidate_workspace_cache();
    // A line number proves nothing about changed contents...
    let range = json!({"diagnostics": false, "changes": [{"path": "a.txt", "edits": [
        {"kind": "replace", "range": {"start": 3, "end": 3}, "text": "3\n"}
    ]}]});
    let stale = registry
        .apply_file_edits(&range, &AtomicBool::new(false))
        .unwrap_err();
    assert!(
        stale.to_string().contains("changed after it was read"),
        "{stale}"
    );
    // ...but a text anchor resolves against the current contents.
    registry
        .apply_file_edits(&replace("ONE", "uno"), &AtomicBool::new(false))
        .unwrap();
    assert_eq!(
        fs::read_to_string(root.join("a.txt")).unwrap(),
        "uno\nTWO\nchanged\n"
    );
    registry.finish_task("task");
}

#[test]
fn line_anchors_edit_without_read_coverage_and_reject_changed_lines() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    fs::write(root.join("c.txt"), "one\ntwo\nthree\nfour\n").unwrap();
    sandboxed(&root);
    let mut registry = registry_for_read_tests(&root);
    registry.begin_task("task");
    let read = json!({"path": "c.txt", "startLine": 1, "endLine": 1});
    let shown: Value =
        serde_json::from_str(&registry.read_file(read.as_object().unwrap()).unwrap()).unwrap();
    assert_eq!(
        shown["lines"],
        format!("1{}|one", super::line_mark("one")),
        "read_file shows two-letter anchors"
    );
    // Line 3 was never read and another line changed meanwhile; its anchor
    // (as a model would have seen it, e.g. via an earlier read) still proves it.
    fs::write(root.join("c.txt"), "ONE\ntwo\nthree\nfour\n").unwrap();
    let anchored = |line: usize, text: &str| {
        json!({"diagnostics": false, "changes": [{"path": "c.txt", "edits": [
            {"kind": "replace", "range": {"start": format!("{line}{}", super::line_mark(text)),
                "end": format!("{line}{}", super::line_mark(text))}, "text": "3"}
        ]}]})
    };
    registry
        .apply_file_edits(&anchored(3, "three"), &AtomicBool::new(false))
        .unwrap();
    assert_eq!(
        fs::read_to_string(root.join("c.txt")).unwrap(),
        "ONE\ntwo\n3\nfour\n"
    );
    // An anchor for content that is no longer there is rejected, and the
    // rejection shows the current line so the retry needs no read_file.
    let stale = registry
        .apply_file_edits(&anchored(2, "TWO"), &AtomicBool::new(false))
        .unwrap_err()
        .to_string();
    assert!(stale.contains("does not match the current file"), "{stale}");
    assert!(
        stale.contains(&format!("2{}|two", super::line_mark("two"))),
        "{stale}"
    );
    registry.finish_task("task");
}

#[test]
fn text_anchors_edit_unread_files_without_granting_line_coverage() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    fs::write(root.join("b.txt"), "alpha\nbeta\ngamma\ndelta\n").unwrap();
    sandboxed(&root);
    let mut registry = registry_for_read_tests(&root);
    registry.begin_task("task");
    // Seen only through a shell command: the anchor is the evidence.
    registry
        .apply_file_edits(
            &json!({"diagnostics": false, "changes": [{"path": "b.txt", "edits": [
                {"kind": "replaceText", "oldText": "beta", "newText": "BETA"}
            ]}]}),
            &AtomicBool::new(false),
        )
        .unwrap();
    // The anchored edit proved line 2 only; line 4 was never shown.
    let range = json!({"diagnostics": false, "changes": [{"path": "b.txt", "edits": [
        {"kind": "replace", "range": {"start": 4, "end": 4}, "text": "D\n"}
    ]}]});
    let unseen = registry
        .apply_file_edits(&range, &AtomicBool::new(false))
        .unwrap_err()
        .to_string();
    assert!(
        unseen.contains("did not display required lines"),
        "{unseen}"
    );
    // The rejection shows those lines and counts them as read.
    assert!(unseen.contains("|delta"), "{unseen}");
    registry
        .apply_file_edits(&range, &AtomicBool::new(false))
        .unwrap();
    assert_eq!(
        fs::read_to_string(root.join("b.txt")).unwrap(),
        "alpha\nBETA\ngamma\nD\n"
    );
    registry.finish_task("task");
}

#[test]
fn foreground_shell_reports_real_partial_output_while_it_runs() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let store = crate::harness::sandbox::SandboxStore::new(&root).unwrap();
    let mut policy = store.load().unwrap();
    policy.workspace_read = crate::harness::sandbox::WorkspaceRead::All;
    store.save(&policy).unwrap();
    let mut registry = ToolRegistry::new_with_bridge_handle(
        BridgeHandle::lazy_for_workspace(root.clone()),
        root.clone(),
        WorkerRegistry::new(Vec::new()).unwrap(),
        PermissionBroker::default(),
    )
    .unwrap();
    let mut updates = Vec::new();
    let args = json!({ "command": "printf first; sleep 1.5; printf second", "mode": "direct" });
    let result = registry
        .run_shell_tool_live(
            args.as_object().unwrap(),
            "",
            &AtomicBool::new(false),
            &mut |payload| updates.push(payload),
        )
        .unwrap();
    let final_value: Value = serde_json::from_str(&result).unwrap();
    assert_eq!(final_value["stdout"], "firstsecond");
    let live: Value =
        serde_json::from_str(updates.first().expect("progress while running")).unwrap();
    assert_eq!(live["status"], "running");
    assert_eq!(live["progress"]["stdoutTail"], "first");
    // Nothing is reported for a stream that has produced no bytes.
    assert!(live["progress"]["stderrTail"].is_null());
}

fn sandboxed(root: &std::path::Path) {
    crate::harness::sandbox::SandboxStore::new(root)
        .unwrap()
        .save(&crate::harness::sandbox::SandboxPolicy::default())
        .unwrap();
}
