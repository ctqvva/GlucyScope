# GlucyScope

A native macOS 14+ menu bar CGM viewer, with a floating Glance panel,
history workbench, widgets, and JugglucoNG Clone support. The app uses Apple
frameworks only; SwiftPM has no third-party dependencies.

## Build and test

```sh
swift test
./build_app.sh                # build, install to /Applications and relaunch
./build_app.sh --no-install   # only stage .build/GlucyScope.app
```

Widget discovery requires an Apple Development signing identity. For an
ad-hoc local build, use `CODESIGN_IDENTITY=- ./build_app.sh`.

## JugglucoNG pairing

In Settings, choose **Pair JugglucoNG phone**. On the same Wi-Fi, open
JugglucoNG → Settings → Synchronization and select GlucyScope under nearby
devices. Enable **Local network discovery** in **Clone network** on the phone
and in **Hybrid network** on the Mac. Nearby visibility and LAN signaling
are separate settings; seeing the Mac in the list does not mean LAN
signaling is enabled.

Away from the LAN, both devices need the same reachable rendezvous service.
Some networks also require a configured TURN relay on the Mac. A phone stuck
at **Put description** has not completed signaling; check rendezvous
reachability and the phone's LAN discovery setting. Pairing preserves the
phone's existing global Clone network settings.

Use the sensor checkboxes in the footer or Settings to show multiple readings
side by side in the menu bar and widgets. Stale sensors keep their last reading,
clearly marked as stale. Only checked live sensors appear together on the chart.
The first fresh checked sensor supplies the primary stats and alerts. With one
fresh sensor selected, the original single-reading display still applies. If
that sensor goes stale, the app can fall back without replacing the explicitly
checked reading in the menu bar or widget.
Use **Chart history only** to inspect an ended or stale sensor without changing
the live source.

## Repository layout

- `Sources/GlucyScope/`: app, models, views, services, and native Clone stack.
- `Sources/GlucyScopeWidgets/`: WidgetKit extension.
- `Tests/GlucyScopeTests/`: protocol, crypto, sensor, and interop tests.
- `Tools/interop/`: optional peer built against a JugglucoNG checkout.
- `Tools/repo-audit.py`: read-only audit of worktrees and unpublished work.
- [Development and preservation workflow](docs/DEVELOPMENT.md).
- [Original design plan](docs/PLAN.md).

Build products and local signing selections are ignored. Keep source work
in commits on named branches, push those branches, and use PRs to integrate
them into `main`.
