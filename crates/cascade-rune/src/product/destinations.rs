use super::*;

fn fixture(kind: &str, platform: &str) -> (Product, Value) {
    let mut p = Product::default();
    p.root = "/work tree".into();
    p.target = "/work tree/Demo.xcodeproj".into();
    p.scheme = "Demo".into();
    p.destination = "TARGET-1".into();
    p.destinations = vec![json!({"udid":p.destination,"kind":kind})];
    let settings = json!({"target":p.target,"platform":platform,"configuration":"Debug",
        "appPath":"/tmp/Build Folder/Demo.app","bundleId":"org.example.demo",
        "executablePath":"/tmp/Build Folder/Demo.app/Contents/MacOS/Demo",
        "launchArguments":["--literal","'a' $(echo hi)\nsecond line"],
        "launchEnvironment":{"TEST_ARG":"hello world","DYLD_FAKE":"unused","9X":"bad"}});
    (p, settings)
}
#[test]
fn runs_keep_scheme_arguments_and_only_install_on_the_requested_destination() {
    for (kind, platform, prefix) in [
        ("mac", "macosx", ""),
        ("device", "iphoneos", "DEVICECTL_CHILD_"),
        ("simulator", "iphonesimulator", "SIMCTL_CHILD_"),
    ] {
        let (p, mut settings) = fixture(kind, platform);
        let mut chain = p.plan(&settings).unwrap();
        if kind == "simulator" {
            assert!(matches!(chain.pop_front(), Some(Stage::Boot)))
        }
        if kind != "mac" {
            let Some(Stage::Install(cmd)) = chain.pop_front() else {
                panic!()
            };
            let args = cmd.get_args().collect::<Vec<_>>();
            assert_eq!(args[args.len() - 2], "TARGET-1");
            assert_eq!(args[args.len() - 1], "/tmp/Build Folder/Demo.app");
        }
        if kind == "mac" {
            let Some(Stage::Install(end)) = chain.pop_front() else {
                panic!()
            };
            let pattern = end.get_args().last().unwrap().to_str().unwrap();
            assert!(pattern.starts_with("^/") && pattern.ends_with("( |$)"));
            assert!(pattern.contains(r"\.app/"));
        }
        let Some(Stage::Launch(cmd)) = chain.pop_front() else {
            panic!()
        };
        assert!(chain.is_empty());
        let args = cmd
            .get_args()
            .map(|v| v.to_str().unwrap())
            .collect::<Vec<_>>();
        assert!(args.ends_with(&["--literal", "'a' $(echo hi)\nsecond line"]));
        if kind == "device" {
            assert_eq!(
                &args[args.len() - 4..args.len() - 2],
                ["--", "org.example.demo"]
            );
        }
        if kind != "mac" {
            assert!(args.contains(&"TARGET-1"));
        }
        let vars = cmd.get_envs().collect::<Vec<_>>();
        assert_eq!(vars.len(), 1);
        assert_eq!(vars[0].0.to_str().unwrap(), format!("{prefix}TEST_ARG"));
        assert_eq!(vars[0].1.unwrap(), "hello world");
        settings["target"] = json!("/other.xcodeproj");
        assert!(p.plan(&settings).is_err());
    }
    let (mut p, v) = fixture("simulator", "iphoneos");
    assert!(p.plan(&v).is_err());
    p.destinations[0]["platform"] = json!("watchOS Simulator");
    assert!(!p.runnable());
    p.destinations[0]["platform"] = json!("iOS Simulator");
    assert!(p.runnable());
}
#[test]
fn cancelling_during_boot_and_reaching_the_limit_never_start_install() {
    for cancel in [true, false] {
        let (mut p, v) = fixture("simulator", "iphonesimulator");
        p.stages = p.plan(&v).unwrap();
        // Keep this test independent of installed runtimes even on a regression.
        p.stages.truncate(1);
        p.stages
            .push_back(Stage::Install(Command::new("/bin/false")));
        let mut s = State::new();
        let (client, requests) = api::test_client();
        s.api = Some(client);
        s.product = p;
        let tx = &mut Tx::default();
        s.advance_product(tx);
        let req = requests.try_recv().unwrap();
        assert_eq!(req.body["method"], "device.boot");
        assert_eq!(req.body["params"]["udid"], "TARGET-1");
        assert!(s.product.active());
        if cancel {
            s.product_control(Control::Stop, tx);
            s.reply(
                req.target,
                Ok(json!({"kind":"booted","device":{"udid":"TARGET-1"}})),
                tx,
            );
            assert_eq!(s.product.status, "Stopped");
        } else {
            s.reply(req.target, Ok(json!({"kind":"boot-limit-reached"})), tx);
            assert!(s.product.status.contains("limit"));
        }
        assert!(!s.product.active());
        assert!(s.product.stages.is_empty() && requests.try_recv().is_err());
    }
}
#[test]
fn simulator_launch_reveals_its_pane_only_in_the_originating_worktree() {
    for same in [true, false] {
        let mut s = State::new();
        preview::product(&mut s);
        if same {
            s.product.root = s.model.folder().to_owned()
        } else {
            s.product.root = "/another".into()
        }
        s.product.booted = Some(json!({"udid":"A","name":"Demo","state":"booted"}));
        s.product
            .stages
            .push_back(Stage::Launch(Command::new("/usr/bin/true")));
        s.advance_product(&mut Tx::default());
        assert_eq!(
            s.viewer.as_ref().map(|v| v.selected.as_str()),
            same.then_some("A")
        );
        s.product.child.take().unwrap().wait().unwrap();
    }
}
