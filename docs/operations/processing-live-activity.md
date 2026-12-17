---
title: Processing Live Activities
summary: Configure APNs delivery and verify recording processing updates on a locked iPhone.
status: current
tags:
  - operations
  - ios
---

# Processing Live Activities

An iPhone recording's existing Live Activity switches to processing when stopped.
It shows recording metadata, each stage's state, completed-step progress, and a
final result for five minutes. Concurrent stages have independent indicators;
progress counts completed stages, not estimated processing time.

The server delivers updates through Apple Push Notification service (APNs), so
updates do not depend on iOS keeping the app running. Apple controls delivery
latency and notification budgets. Stage changes and completion use APNs priority
`10` for prompt delivery; unchanged freshness heartbeats use priority `5` so they
can be deferred without consuming the high-priority update budget. HTTP 200 means
Apple accepted a push, not that the phone displayed it. Upload still requires the existing app sync
path: a recording stopped offline must reach the server before processing starts.

## Server configuration

Create an APNs signing key in the Apple Developer account that signs the app.
Keep the `.p8` file outside the repository and restrict its filesystem permissions.
Set these variables in the server process/service environment, then restart:

- `LIMITLESSER_APNS_KEY_PATH`: absolute path to the `.p8` key.
- `LIMITLESSER_APNS_KEY_ID`: signing key ID.
- `LIMITLESSER_APNS_TEAM_ID`: developer team ID.
- `LIMITLESSER_APNS_BUNDLE_ID`: defaults to `org.example.limitlesser`.

Enable Push Notifications for the app identifier and regenerate provisioning
profiles as necessary. Debug builds use the sandbox APNs environment; Release
builds use production. Override `APNS_ENVIRONMENT` and `APS_ENVIRONMENT` together
if using a differently signed build (sandbox/development or production/production).
The widget extension does not need a push entitlement.

Tokens are registered under the recording owner's existing authentication and
stored in SQLite. Rotation preserves the registration's expiry. Delivery retries
with backoff, removes invalid tokens, and expires registrations after eight hours.
No APNs credentials means no server pushes: the app can still refresh activities
while it runs, but cannot guarantee updates when locked. The registration endpoint
returns `push_enabled` to distinguish this configuration.

## Device verification

1. Build/sign/install with a provisioning profile that includes Push Notifications.
2. Start a recording online and allow time for ActivityKit to issue/register its token.
3. Stop, lock the phone, and leave the app suspended throughout processing.
4. Verify stage changes on the Lock Screen and in the expanded Dynamic Island.
5. Verify title, fixed recording duration and chapter count; the recording timer must stop.
6. Verify completion ends the activity and leaves its final result visible briefly.
7. Repeat with a blocked stage, a failure, an offline stop/reconnection and a second
   recording started while the first processes.
8. Restart the server during processing and verify updates resume.

Simulator builds and mocked APNs tests do not prove real-device delivery.
