# Fleet alerts to the phone, from the hub: design

Drafted and built 2026-12-04. Extends `DESIGN-fleet.md`; the single-Mac alert and Bark design is unchanged when there
is no fleet.

## 1. The problem today

- Every Mac raises its own alerts (risks and issues, `AlertEngine`) and, if Bark is set up **on that Mac**, pushes them
  itself (`AlertCenter.push`). With five Macs that is five places to paste a Bark key and five sets of push settings.
- A Mac that crashes, loses power or drops off the network cannot push anything about itself. Only the hub can see
  that it went quiet, and today the hub only writes `host_offline` on the timeline; nobody is told unless the hub Mac's
  app happens to be running and posts a macOS notification.
- What reaches the hub about an alert is a timeline event with a label (`alert_risk`, `alert_issue`, `alert_end`). It has
  no alert id, no "what" or "to do", no AI finding, and `alert_end` cannot be matched to the alert it ends. The hub
  cannot tell the phone anything useful from that.
- A hub run in Docker on Linux has no app at all, so the hub Mac's notifications do not exist there.

## 2. What changes

1. **Macs send their alerts to the hub as records**, not only as timeline labels: rule, level, subject, VM name, title,
   what, to do, opened, closed, AI finding.
2. **The hub keeps a fleet alert table** and raises one alert of its own: **"<Mac> stopped reporting"**.
3. **The hub pushes to one Bark device** (or several, see §8) for the whole fleet, with one set of push settings.
4. **A Mac in such a fleet stops pushing by itself**, so nothing arrives twice, and takes over again only while it
   cannot reach the hub.

The hub stays monitoring-only. No AI runs on the hub: causes come from each Mac's own AI agent and travel with the
alert (house rule: alert text states facts; the AI finds causes).

## 3. Wire: alerts in the upload

`IngestBatch` gains an optional field, so older hubs ignore it and older Macs simply never send it (no API version bump):

```swift
public struct AlertRecord: Codable, Equatable {
    var localID: Int64          // the Mac's alert row id; with the host, the alert's identity on the hub
    var rev: Int64              // the row's change number on the Mac
    var rule: String, level: String, subject: String, vmKey: String?
    var title: String, what: String, todo: String
    var opened: Int64, closed: Int64?
    var finding: String?, findingAt: Int64?
    var phone: Bool             // this Mac's rule is marked "push to phone"
    var pushedLocally: Bool     // this Mac already pushed it itself (it could not reach the hub at the time)
    var outranked: Bool         // a stronger issue for the same subject is open; nothing to say about this one
}
public var alerts: [AlertRecord]?
```

On the Mac the `alert` table gains `rev` (a counter bumped on insert, update and close) and `pushed_local`. The uploader
gets a fourth cursor, `alertRev`, and sends every row whose `rev` is past it. Updates and closings are therefore just
newer revisions of the same row; the hub upserts on `(host, localID)`. Replays are harmless.

`IngestReply` gains `pushesAlerts: Bool`: the hub tells each Mac whether it is pushing for the fleet (§6).

## 4. Hub: the fleet alert table

`HubStore` gets:

```
fleet_alert(id, host_id, local_id NULL, rule, level, subject, vm_key, vm_name, title, what, todo,
            opened, closed, finding, finding_ts, phone, pushed_local, outranked,
            push_state, push_id, UNIQUE(host_id, local_id))
push_outbox(id, push_id, title, body, level, grp, created, attempts, next_try, last_error)
hub_setting(key PRIMARY KEY, value)
```

- Rows from Macs carry `local_id`; the hub's own alerts have none.
- `push_state`: `none` → `sent` (opening went out) → `ended` (closing went out). Kept so a restart of the hub never
  pushes the same thing twice.
- Retention: closed alerts 90 days, like events. The outbox keeps an undelivered push six hours, like `BarkSender`.

### The hub's own alert: a Mac stopped reporting

`noteOfflineChanges` already decides online / offline / asleep every 15 s. On top of it:

- **Offline for 5 minutes** (not asleep) opens an issue *"Stopped reporting"* on that Mac. What: "Nothing has arrived
  from it for 6 min. 3 VMs were running then." (no clock time: a hub in Docker usually runs in UTC). To do: "Check that the Mac is on and on the network." Asleep never alerts: the Mac said
  goodbye.
- Coming back closes it. The ending is pushed even if "Endings" is off, because this is the one push that answers
  "is it still down?".
- While a Mac is offline its own open alerts are frozen as last reported; they are not closed by the hub.

The 5 minutes is a hub setting (`offline_after_minutes`), since a laptop on a flaky network may want longer.

## 5. Hub: deciding what to push

A `HubNotifier` (in `UTMWatchFleet`, Foundation only so it runs on Linux) runs after each ingest and each offline check.
For each alert whose state changed:

| Change | Pushed when |
|---|---|
| Opened, issue | "Issues" is on and the Mac's rule says phone, and it is not outranked |
| Opened, risk | "Risks" is on and the Mac's rule says phone, and it is not outranked |
| Mac stopped reporting | "Macs that stop reporting" is on |
| AI finding added | "AI findings" is on and the opening was pushed; sent passive with the same push id, so it replaces the first on the phone without ringing |
| Closed | "Endings" is on and the opening was pushed (always for "stopped reporting") |

And never:

- an alert that arrives **already closed** (a Mac catching up after an outage sends its backlog; the phone does not need
  yesterday's resolved alerts), and never one opened more than 30 minutes before the hub first heard of it unless it is
  an issue still open. Those go into the fleet window but not to the phone;
- an alert with `pushedLocally` (the Mac already told the phone; the hub only adopts the push id so the ending and the
  finding still replace it);
- anything from a revoked Mac.

**Storms.** Once 5 openings have gone out within 2 minutes (a switch died and every Mac lost its link), further openings
join one summary push, *"7 more alerts on 4 Macs"*, listing each Mac and title. It rings once and is then updated in
place, quietly, under the same id. Two minutes with no new opening ends the storm. Alerts in a summary get no finding
or ending pushes, and neither do alerts a Mac pushed itself: the phone was not told about them by the hub.

**Per-rule choice stays on each Mac.** The "push to phone" switch on each rule keeps meaning what it says; the hub
honours it. The hub's settings choose levels and kinds of news, not rules, so nothing has to be configured twice.

## 6. No double pushes

- A Mac whose last upload reply said `pushesAlerts: true` does not push alerts itself. Its Settings › Alerts › Phone
  section says "Pushes come from your fleet's hub" instead of asking for a key.
- If that Mac cannot reach the hub for 5 minutes and it has a Bark key of its own (its Phone switch, relabelled "Push
  issues myself while the hub cannot be reached"), it pushes **issues** itself, marks
  them `pushed_local`, and the hub later skips them (§5). With no key of its own it stays quiet; the hub will push the
  "stopped reporting" issue for it anyway, which is the one that matters when the link to the hub is down.
- So a Mac needs no Bark setup at all once it reports to a pushing hub; its own key is an optional fallback.
- A Mac on an app version from before this change sends no alert records, so the hub has none of its alerts to push.
  It keeps pushing by itself if it has a key (nothing arrives twice), and the hub still pushes "stopped reporting" for
  it. Update it to drop its own Bark setup.
- The hub Mac's existing macOS notifications for other Macs (`FleetController.pollEvents`) stay as they are: they are
  on the Mac, not the phone.

## 7. The push itself

Built with the existing `BarkPush` (Foundation only, already in `UTMWatchStore`):

- Title: `Issue · Studio: macOS 26 at its CPU limit`. The Mac's name always leads, since the phone now hears from many.
- Body: the alert's *what*; after an AI finding, *what* then the finding.
- `group`: the Mac's name, so Bark stacks pushes per Mac.
- `id`: SHA-256 of `hub-id|host-uuid|local-id` (the hub's own `Sha256` in `Wire.swift`; CryptoKit is not on Linux).
  Says nothing about the Mac or its VMs' paths, like today's ids.
- Level: issues `timeSensitive` when "Urgent issues" is on, otherwise `active`; findings `passive`.
- Sending: `URLSession` from FoundationNetworking on Linux. Delivery goes through `push_outbox`, tried every minute
  for six hours, so a push raised while the hub's internet is down still arrives, and survives a hub restart.

## 8. Settings and setup

The Bark key lives on the hub, in `hub_setting` (the database is already private to the hub's owner; mode 0600).

**Hub hosted by the app.** Settings › Fleet, hosting state, gains a **Phone** block:

- "Push fleet alerts to my iPhone with Bark" switch.
- Device keys (several separated by commas; a pasted Bark address is taken apart) and server, with "Use this Mac's key"
  when this Mac already has one, and "Send a test".
- Push: Issues ☑ · Risks ☐ · Macs that stop reporting ☑ (after 5 min) · AI findings ☑ · Endings ☐ · Urgent issues ☑.
- The app writes these straight into the hub's database, which it already opens for tokens and enrolled Macs; the
  running hub reads them before every round (every 10 seconds).

Turning it on also switches off this Mac's own pushes (§6): the hub Mac is a member of its own fleet.

**Hub in Docker.** Same settings by command line or environment:

```
docker compose exec hub utmwatch-hub push set --key AbCd1234… [--server https://api.day.app] [--risks on] [--endings off]
docker compose exec hub utmwatch-hub push test
docker compose exec hub utmwatch-hub push show          # the key is shown masked
```

`UTMWATCH_BARK_KEY` / `UTMWATCH_BARK_SERVER` in `compose.yaml` work too and win over the database.

**More than one phone** (two people, or phone and iPad): the key field takes several keys, one per line, each pushed
the same message. Bark itself has no device groups, so this is the simplest honest answer.

## 9. Fleet window and MCP

Small, but it falls out of the table for free:

- The fleet overview's "Needs attention" filter uses open fleet alerts instead of guessing from events, and each Mac
  row shows its open issue and risk counts in the alert colours.
- **Alerts tab** in the fleet window, beside Macs, counting open alerts: every alert the hub holds (90 days), open ones
  first and then one group per day, each with its level, Mac and VM, when it began, how long it lasted and what the
  phone was told. A search (every word must appear in the title, text, AI finding, Mac or VM), Issues/Risks, one Mac,
  and a period of 24 hours to 90 days narrow it; the hub does the searching and returns at most 500. Beside the list,
  the chosen alert in full, with "Show this moment" (that Mac's history at the moment it began) and "Open <Mac>".
  Approved from the canvas prototype on 2026-12-04.
- Storage: an alert is about 0.5 KB, so 90 days of a busy fleet is a few megabytes; the hub's size is its readings.
- API: `GET /v1/alerts?since=&host=&q=&level=&limit=` for readers.
- MCP: in a fleet, `list_alerts` takes `mac` (a name, a UUID, or `"all"`), read from the hub, and says what the phone
  was told about each alert.

## 10. Build order (all built)

1. Wire + Mac side: `rev`, `pushed_local`, the alert cursor and `alerts` in the batch. Selftest: an alert opened,
   updated with a finding and closed arrives on an in-process hub as one row with three revisions applied.
2. Hub table, "stopped reporting" alert, `HubNotifier` decisions with an injected sender. Selftests for every row of the
   table in §5, the backlog rule, the storm summary and restart-without-repeat.
3. Outbox and real sending, `utmwatch-hub push …` commands, env variables, Docker image.
4. App: the Phone block in Settings › Fleet (prototype first), the member Mac's Phone section text, the §6 hand-over.
5. Fleet window counts and MCP `mac: "all"`.

Steps 1–3 are useful on their own to a Docker hub; step 4 is when the app shows it.

## 11. Open points

- **Quiet hours** (no pushes 23:00–07:00 except issues)? Left out of the first version; Bark's own Focus handling on
  iOS covers most of it.
- **Offline threshold default**: 5 minutes is a guess between a Wi-Fi blip and a real outage; to be checked against
  the hub's recorded `host_offline` history before release.
- **The hub itself going down** cannot be pushed by the hub. A Mac whose uploads fail for 5 minutes and has its own
  key could push "The fleet hub is not answering" once; proposed as part of §6.
