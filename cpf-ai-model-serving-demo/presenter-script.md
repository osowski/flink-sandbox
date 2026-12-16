# Catching a card-testing attack with AI functions on CP Flink (presenter script)

The screen is your CMF UI's Flink SQL interface. **Every** Flink SQL statement in this script runs with catalog **`_env_prod`**, database **`default`**, on pool **`card-auth-pool`**. Each step repeats this in its own **Run in** line, and each SQL file says it in its header. The Kafka tables are fully qualified (`` `kafka-cat`.`kafka-db`.`card_auth.*` ``) and so are the datagen tables (`` `_env_prod`.`default`.`card_auth_ticks_*` ``). Even so, the AI functions only work with `_env_prod` / `default` as the *current* catalog and database, so never change that setting. Every `kubectl` command runs in a terminal from this folder, with your cluster's kube context.

**Names in this script.** This script expects the AI model servers and functions set up by following [Set Up AI Functions](https://docs.confluent.io/cp-flink/current/jobs/sql-statements/ai/set-up-ai-functions.html), and the example names in `k8s/` and `sql/` match that page (`prod`, namespace `flink`). If you changed any of them for your cluster (see the README), read yours wherever this script shows the example:

| Example | What it is |
|---|---|
| `prod`, `_env_prod`, `default` | The CMF environment the AI functions were set up in, its catalog and database |
| `kafka-cat`, `kafka-db` | The CMF Kafka catalog and database the topics show up in |
| `flink` | The namespace CFK creates the demo's objects in |
| `card-auth-pool` | The demo's compute pool. Its pods run in the environment's Kubernetes namespace, so the pod checks use `-A` |
| `(0 - 6)` | The generators' clock: rehearsal offset, then US Central's UTC offset (CST) |

**Two ways statements start.** The long-running statements are FlinkStatement resources that CFK creates in CMF: the datagen tables (`k8s/04-sources.yaml`), the three generators (`k8s/05-generators.yaml`) and the detector (`k8s/06-detector.yaml`). Start, stop and delete them with `kubectl` only, never from the CMF UI, or CFK and CMF disagree about them. They still show in the CMF UI's statement list under their `card-auth-*` names. Everything else is a SELECT, or the attack, and you paste it into the CMF UI: open the file in `sql/` locally and paste it into the editor. The attack is the only UI statement with a set name: type `card-auth-attack` into the **Name** field before you run it. Ad-hoc queries keep the UI's generated name. The only SQL written out in this script is the two pieces that have no file (the morning rate check and the teardown `DROP`s).

> **Tested end to end** on one cluster in December 2026: the generators and their rates, the detector on quiet traffic, peek, volume and forecast, and the attack (rehearsed twice). The datagen tables, generators and detector have since run as FlinkStatements (`04`-`06`). **Not run yet:** Act 3's `kubectl delete`, and Reset. Numbers in *[brackets]* are what the design expects; read the real ones off the screen. The CMF UI shows times in UTC unless you set the time zone (section 2).

---

## 1. Morning-of setup (do only)

**First time on a cluster:** check *Prerequisites* in the README (the TTM model server and functions set up by following [Set Up AI Functions](https://docs.confluent.io/cp-flink/current/jobs/sql-statements/ai/set-up-ai-functions.html), with the TTM endpoint in both statement-default blocks), edit the example names in `k8s/` and `sql/`, then create the pool, topics and schemas once: `kubectl apply -f k8s/01-topics.yaml -f k8s/02-schemas.yaml -f k8s/03-compute-pool.yaml`.

History builds up in real time, so the generators' start time sets how much Act 1 can show. Start the generators **at least 240 minutes (4 hours) prior** to the demo for a few hours of history in Act 1. The bare minimum is **20 minutes prior**, since the forecast needs 20 minutes of traffic per merchant.

**Don't run the attack or Act 3 after this morning's setup.** Both stay in the Act 1 tabs' history for hours: a Voltway minute of about 9,000 and a FreshFields hole. Rehearse them the evening before; step 2 below clears them.

**For a rehearsal outside business hours,** set the offset so the generators think it's mid-day: `(-4 - 6)` from about 3-6pm CT (`(-4 - 5)` under daylight saving), then rehearse Act 1 no sooner than 20 minutes after the generators start. Rehearse Act 2 any time 5 minutes after the detector starts.

> **⚠ Changing `(0 - 6)`.** The generators' clock is `(0 - 6)` in **`k8s/05-generators.yaml`**, three times, once per generator. The first number is the rehearsal offset; the second is CT's UTC offset. Change all three together:
>
> - **Rehearsal outside business hours:** first number to `-4` (from about 3-6pm CT), so `(-4 - 6)`.
> - **Demo day:** first number back to `0`, so `(0 - 6)`. Morning-of step 4 and the pre-demo checklist both check it.
> - **Daylight saving:** the second part is `- 6` from the first Sunday in November to the second Sunday in March (CST) and `- 5` the rest of the year (CDT).
> - **Another time zone:** put its UTC offset on the day in the second part (`(0 + 1)` for CET, `(0 + 2)` for CEST) and read "CT" in this script as your time zone. The merchants keep business hours on that clock. Whole-hour offsets only; a half-hour zone is untested.
>
> Check with `grep -n '3600 + 86400' k8s/05-generators.yaml`: three lines, all with the same pair. A statement's SQL can't change once its resource exists, so `kubectl apply` **rejects** an edited file. Apply the change by deleting and re-applying: `kubectl delete -f k8s/05-generators.yaml`, then `kubectl apply -f k8s/05-generators.yaml`. Do that before the detector starts if you can: the traffic gap while the generators restart would likely raise DROP alerts.

1. **Delete every statement on `card-auth-pool`** so the names and the pool's 16 slots are free for today.
   **Run in:** terminal, for the generators and detector:
   ```bash
   kubectl delete -f k8s/06-detector.yaml -f k8s/05-generators.yaml --ignore-not-found
   ```
   **Run in:** CMF UI, for the rest: stop and delete `card-auth-attack` and the leftover ad-hoc queries (the `cmf-ui-…` names). Leave the four `card-auth-src-*` statements: they're COMPLETED and hold no slots.
2. Start from a clean slate. Delete and re-apply the topics and schemas.
   **Run in:** terminal.
   ```bash
   kubectl delete -f k8s/02-schemas.yaml -f k8s/01-topics.yaml --ignore-not-found
   kubectl apply  -f k8s/01-topics.yaml  -f k8s/02-schemas.yaml
   kubectl -n flink get kafkatopic card-auth-authorizations card-auth-alerts
   kubectl -n flink get schema card-auth-authorizations-value card-auth-alerts-value
   ```
   All four should show `CREATED`. If one doesn't yet, wait 30 seconds and run the two `get` lines again; Kafka can take a moment to finish deleting the old topic. **Not managing topics with CFK?** Delete and recreate the two topics (1 partition each) and their `<topic>-value` subjects yourself instead.
3. Check the pool (terminal): `kubectl get pods -A | grep card-auth-pool` shows 1 JobManager and 4 TaskManagers, all `Running`.
4. **⚠ `(0 - 6)` check.** Set the rehearsal offset back to `0` in **`k8s/05-generators.yaml`**: `grep -n '3600 + 86400' k8s/05-generators.yaml` must show `(0 - 6)` on all three lines (or `(0 - 5)` under daylight saving). See *Changing `(0 - 6)`* above.
5. **Run in:** terminal. Make sure the datagen tables exist. `IF NOT EXISTS` makes this safe to re-run, and it completes either way:
   ```bash
   kubectl apply -f k8s/04-sources.yaml
   kubectl -n flink get flinkstatement card-auth-src-main card-auth-src-freshfields-main card-auth-src-freshfields-trickle card-auth-src-attack
   ```
   All four show `COMPLETED`.
6. **Run in:** terminal. Start the three generators:
   ```bash
   kubectl apply -f k8s/05-generators.yaml
   ```
   In the CMF UI's statement list, `card-auth-gen-main`, `card-auth-gen-freshfields-main` and `card-auth-gen-freshfields-trickle` show RUNNING. Go by the CMF UI: `kubectl get flinkstatement` can keep showing `PENDING` for a running statement.
7. **Run in:** CMF UI, catalog `_env_prod`, database `default`, pool `card-auth-pool`. Wait 10 minutes, then check the rates with this query for 3 minutes, against the column for the time of day, each within 15%. The noon column matched within 5% in rehearsal; the 9am and 10am columns are computed from the same curves. **Stop the query afterwards**, so it doesn't hold a slot.

   | Merchant | Before 8am CT | 9am CT | 10am CT | Noon CT |
   |---|---|---|---|---|
   | Voltway Electronics | ~120 | ~310 | ~430 | ~580 |
   | ByteCart Online | ~100 | ~260 | ~360 | ~490 |
   | Skyline Air | ~60 | ~155 | ~210 | ~290 |
   | Harbor Grocers | ~27 | ~465 | ~640 | ~870 |
   | RoadStar Fuel | ~21 | ~365 | ~500 | ~680 |
   | FreshFields Market | ~36 | ~620 | ~855 | ~1,160 |
   | Copper Kettle Bistro | ~12 | ~80 | ~100 | ~400 |

   ```sql
   SELECT
     window_start,
     merchant_name,
     COUNT(*) AS per_minute
   FROM TABLE(
     TUMBLE(
       TABLE `kafka-cat`.`kafka-db`.`card_auth.authorizations`,
       DESCRIPTOR(`$rowtime`),
       INTERVAL '1' MINUTE
     )
   )
   GROUP BY
     window_start,
     window_end,
     merchant_name;
   ```
8. **Run in:** terminal. **At least 10 minutes after 8am CT** (the 8am opening jump would otherwise alert), start the detector. It needs a quiet stretch on the clock before the demo, which is why it runs from here and not on stage.
   ```bash
   kubectl apply -f k8s/06-detector.yaml
   ```
   `card-auth-detector` shows RUNNING in the CMF UI's statement list.
9. **Run in:** CMF UI, catalog `_env_prod`, database `default`, pool `card-auth-pool`. Open the alerts tail (`21-alerts-tail.sql`) and leave it open for **10 minutes**. No rows means the traffic and the rule are quiet. If anything shows up, stop: the thresholds need tuning before the demo. Then stop this query; tab 5 gets a fresh one later.

## 2. Pre-demo checklist (do only)

Run this just before the meeting starts. Everything except the attack is already running when you walk on: the detector needs its quiet stretch, and the forecast takes about 90 seconds to fill.

- [ ] `card-auth-gen-main`, `card-auth-gen-freshfields-main`, `card-auth-gen-freshfields-trickle` and **`card-auth-detector`** are **RUNNING**.
- [ ] The time is between **9am and 5pm CT**. Outside it, the opening and closing steps in the traffic curves can trigger alerts.
- [ ] **⚠ `(0 - 6)`:** each running generator's SQL in the CMF UI shows **`(0 - 6)`** (or `(0 - 5)` under daylight saving), so the rehearsal offset is 0. If one shows another number, fix `k8s/05-generators.yaml`, then delete and re-apply it (see *Changing `(0 - 6)`*). That stops all three generators briefly, and the gap will likely raise DROP alerts. After the re-apply, restart the detector as Reset steps 1 and 3-5 describe.
- [ ] No statement named `card-auth-attack` exists (delete a COMPLETED one from rehearsal), so the name is free.
- [ ] Nothing else is RUNNING on `card-auth-pool`: no rate-check query, no leftover ad-hoc query. On stage you'll have 9 statements on the pool's 16 slots, and the attack needs a free one.
- [ ] A terminal is open in this folder, on your cluster's kube context, with Act 3's command typed in but **not run**:
  ```bash
  kubectl -n flink delete flinkstatement card-auth-gen-freshfields-main
  ```
- [ ] Log in to the CMF UI fresh, then open six tabs, in this order. **Every one** shows catalog `_env_prod`, database `default`, pool `card-auth-pool`. If you want CT times on screen, set `table.local-time-zone` = `America/Chicago` (or your zone) now (times show as UTC otherwise); a running query can't change it. Start the four queries at least **5 minutes** before you go on, so they're RUNNING and the forecast has filled (about 90 seconds for 4 hours of history). The generators must have run for **at least 20 minutes**, or the forecast has nothing to show:

  | Tab | What's in it | State |
  |---|---|---|
  | 1. Peek | `10-act1-peek.sql` | running |
  | 2. Volume | `11-act1-volume-1min.sql` | running |
  | 3. Forecast | `12-act1-forecast.sql` | running |
  | 4. Detector | the `card-auth-detector` statement's page, showing its SQL | RUNNING |
  | 5. Alerts | `21-alerts-tail.sql` | running, empty |
  | 6. Attack | `22-attack.sql` pasted in, Name field set to `card-auth-attack` | **not run** |

- [ ] The Alerts tab (5) is still empty.

---

## 3. The demo

**Run in:** every tab below was set up in the pre-demo checklist with catalog `_env_prod`, database `default`, pool `card-auth-pool`. On stage you **run** only one thing (tab 6, the attack) and **stop** only one thing (`card-auth-gen-freshfields-main`, from the terminal). Everything else is already running; you switch tabs and talk.

### Framing (0-5 min)

**Do this:** Nothing to run. Tab 1 (Peek) is on screen.

*Corvane Card is a made-up company. Put the room's company in its place, and fit the first sentence to the part of the payments chain it owns and why it sees both bad days.*

**Say this:** "Corvane Card issues cards and processes payments for thousands of merchants. That means you see both kinds of bad day. One is fraud, where someone is hammering a merchant with stolen cards. The other is an outage, where a merchant suddenly goes quiet. Today I'll show you one streaming pipeline that catches both as they happen, with a pretrained model, no training and no data science backlog."

### Act 1: normal traffic, the planning view (5-12 min)

#### Step 1

**Do this:** Show **tab 1 (Peek)**, running `sql/10-act1-peek.sql`.

**Say this:** "This is the live feed: card authorizations for seven merchants across online electronics, grocery, an airline, fuel and a restaurant. The names are made up and the traffic is synthetic, but it keeps business hours, with the grocers and fuel open 8 to 6 and the bistro until 8 with a lunch and dinner rush."

#### Step 2

**Do this:** Switch to **tab 2 (Volume)**, running `sql/11-act1-volume-1min.sql`.

**Say this:** "Same stream, rolled up per merchant per minute. That's everything since this morning plus every minute as it closes. You can see where each merchant sits right now and how it's been trending. Every merchant has its own rhythm, which is exactly why one fixed threshold doesn't work."

#### Step 3

**Do this:** Switch to **tab 3 (Forecast)**, running `sql/12-act1-forecast.sql`. Scroll to the `AI_FORECAST` call.

**Say this:** "Now I've added one function call, `AI_FORECAST`, with `PARTITION BY merchant_name`. That one line gives every merchant its own forecast from a pretrained time-series model, TTM, running next to Flink in the cluster. There's no training step and nothing per merchant. Each row shows the next minute and 30 minutes out, with a low and a high. That's a capacity planner's view: what volume to expect in the next half hour, merchant by merchant."

**Do this:** In the results view, filter `merchant_name` to `Voltway Electronics` and scroll to the newest rows.

**Say this** (pointing at Voltway's rows): "For each minute, the model gives its best guess for the next one and a low-to-high range around it, and the range moves with each merchant's own rhythm. It's a probability band, not a promise, and real traffic steps outside it now and then. That's exactly why the next part doesn't alert on the band alone."

### Act 2: the attack, the seconds view (12-25 min)

#### Step 4

**Do this:** Switch to **tab 4 (Detector)**: the `card-auth-detector` statement's page in the Flink SQL UI, running since before the meeting (`k8s/06-detector.yaml`). Scroll through its SQL to the `AI_DETECT_ANOMALIES` call and the `CASE` rule under it.

**Say this:** "Planning works minute by minute. Fraud doesn't wait that long, so this detector has been watching every merchant every 5 seconds since before we started talking. For each window, `AI_DETECT_ANOMALIES` asks the model what it expected, with a band around it. Then a plain business rule decides what's worth an alert: more than double the top of the band, or less than half the bottom. The model draws the band, your rule decides what wakes someone up. Alerts go to a Kafka topic, so anything downstream can act on them: a case queue, a block list, a page."

#### Step 5

**Do this:** Switch to **tab 5 (Alerts)**, running `sql/21-alerts-tail.sql`.

**Say this:** "This is the alerts topic, where anything that needs a human ends up. It's been running the whole time we've been talking, and it's empty. That's the point: seven merchants, real traffic patterns, and nothing is crying wolf."

#### Step 6: the attack

**Do this:** Switch to **tab 6 (Attack)**, with `sql/22-attack.sql` pasted in. Don't click yet.

**Say this:** "I'm going to play the attacker. Here's how card testing works. Someone buys a pile of stolen card numbers, and before they use them for anything big, they want to know which ones are still live. So they find an online merchant and fire thousands of tiny charges at it, a dollar here, two dollars there. The ones that clear are the cards worth selling or using. For the merchant it shows up as chargebacks weeks later. For an issuer it's the early warning that a batch of cards is compromised. This one INSERT is my attack: 150 fake authorizations a second for 45 seconds, 50 cents to two dollars each, into the same topic the real traffic uses. That's about fifteen times Voltway's normal volume. Nothing tells the detector it's coming."

**Do this:** Check that the Name field says `card-auth-attack`, click **Run**, and switch straight to **tab 5 (Alerts)**. In rehearsal the attack's rows were flowing within 5 seconds of the click. Its status in the UI trails by about 10 seconds.

**Say this** (while you wait, *[10-20]* seconds): "The detector scores every 5-second window as it closes. Let's see what it makes of that."

**Do this:** Expect two SPIKE rows, one per 5-second window, before the model's band catches up with the burst (both rehearsals: two). The first is often a partial window, so take *expected* from the first row and *saw* and the ticket from the second.

**Say this** (when the first SPIKE row lands; read the numbers off the message): "There it is. Voltway was expected to run around *[~600]* a minute and the model saw *[~9,600]*. The average ticket fell from around $240 to *[~$16]*, because thousands of one-dollar tests are swamping the real sales. That's the card-testing signature, volume up and ticket size down, caught in seconds from the first bad authorization."

#### Step 7

**Do this:** Stay on tab 5. The attack statement finishes on its own after 45 seconds.

**Say this:** "The burst ended by itself, and nobody had to set a threshold for Voltway. If you added a merchant tomorrow, the same statement would cover it."

**Say this** (if a DROP for Voltway lands about a minute after the attack, as it did in the rehearsal with a freshly started detector): "And that one is the model noticing the attack stopped. It had adjusted to the burst, and now Voltway is back to normal, which looks low next to that. In production you'd hold off recovery alerts for a few minutes after an incident."

### Act 3: the silent merchant (25-32 min)

#### Step 8

**Run in:** terminal (typed in during the pre-demo checklist).

**Do this:** Press Enter on the delete command for **`card-auth-gen-freshfields-main`**. Deleting its resource stops the statement and removes it from CMF. Don't stop or delete it from the CMF UI: CFK still has the resource and would recreate it. Leave `card-auth-gen-freshfields-trickle` running. How long the delete takes hasn't been timed; allow up to a minute, plus *[10-20]* seconds for the DROP.
```bash
kubectl -n flink delete flinkstatement card-auth-gen-freshfields-main
```

**Say this:** "The other bad day is quieter. FreshFields Market is the biggest merchant in this set. I've just cut off most of its traffic, the way a broken terminal integration or a processor outage would. A few transactions still trickle in, which is what makes this hard to see in a dashboard."

**Do this:** Switch to **tab 5 (Alerts)**.

**Say this** (while you wait): "Think about what this looks like on a dashboard. FreshFields isn't at zero, so an 'is it down?' check stays green. You'd have to know what normal looks like for FreshFields at this hour on a weekday, and the model does."

**Say this** (when the DROP row lands): "Same model, same statement, opposite direction. FreshFields was expected at *[~1,100]* a minute and is seeing *[~60]*. For a network that's the first sign of an outage, and it shows up before the merchant calls you."

**Do this:** Leave FreshFields stopped through the close and Q&A. Restarting it while the detector runs would raise a SPIKE as it comes back; Reset brings it back safely.

### Close (32-38 min)

**Do this:** Leave the alerts tab on screen.

**Say this:** "Let me pull it together. One `PARTITION BY merchant_name` covered every merchant, with its own rhythm, at once. The model is pretrained, so there was no training and no feature work. The model draws the band and your business rule decides what pages someone, and you can tune that rule per merchant or per segment. And all of it runs as Flink SQL on Confluent Platform, right next to the data. One honest caveat: `AI_FORECAST` and `AI_DETECT_ANOMALIES` are preview features in Confluent Platform for Apache Flink today, and their interfaces might change in future releases."

### Q&A (38-45 min)

---

## 4. If something goes wrong

- **"This environment does not have CREATE TABLE permissions for database kafka-db"**, or an AI function error about the catalog. The editor's current catalog has fallen back to `kafka-cat`. Set catalog `_env_prod` and database `default` (or statement properties `sql.current-catalog` / `sql.current-database`) and re-run.
- **No alert 30 seconds after you click Run.** Don't go by the attack's status: it trails by about 10 seconds. Check that `card-auth-detector` hasn't failed and that nothing extra is holding the pool's slots (statement list), then `kubectl get pods -A | grep card-auth-pool`. Say: *"The detector waits for each 5-second window to close before it scores, so give it a moment."* If it still hasn't fired, switch to tab 1 (Peek) to show the flood of $1-2 Voltway rows, and say what the alert would show.
- **A tab shows an error or stops updating** (for example, the UI session expired). Log in again and re-run that tab's file; it takes 10-20 seconds, so talk over it. For tab 5, re-run it before the attack, since it only shows alerts written after it starts.
- **`card-auth-detector` FAILED or restarted.** In the terminal, `kubectl delete -f k8s/06-detector.yaml`, then `kubectl apply -f k8s/06-detector.yaml`. It's scoring within about 20 seconds (with a few hours in the topic: it reads the whole topic before it keeps the last 3 minutes, so a fuller topic takes longer). If that happens after the attack, Reset step 3's 4-minute wait applies.
- **A false alert mid-demo.** Say: *"That's the rule threshold talking. The model flagged something unusual, and in production you'd tune that rule per merchant."* Then carry on.
- **The forecast query is slow to fill.** It makes one model call per merchant per minute of history, so a few hundred to over a thousand calls. Talk through the columns while it fills.

## 5. Reset between runs

1. **Run in:** terminal, `kubectl delete -f k8s/06-detector.yaml`. In the CMF UI, delete the completed `card-auth-attack`.
2. If Act 3 deleted `card-auth-gen-freshfields-main`, re-apply the generators file. Only the missing statement is created; the other two are unchanged.
   ```bash
   kubectl apply -f k8s/05-generators.yaml
   ```
   It shows RUNNING again in the CMF UI's statement list. **⚠ `(0 - 6)`:** the file must still hold the pair the running generators use. If you've edited it since they started, apply rejects the two running statements but still creates FreshFields with the new pair, so the generators end up on different clocks: delete and re-apply the whole file instead.
3. Wait until **at least 4 minutes** have passed since the last incident (the attack ending, or FreshFields coming back). The detector scores the last 3 minutes when it starts, so anything newer would alert again.
4. **Run in:** terminal, `kubectl apply -f k8s/06-detector.yaml`. It's scoring live within about 20 seconds (longer with a full day in the topic) and doesn't remember the incidents.
5. Wait 5 minutes with the alerts tail open. No alerts means you're ready. A restarted detector has only a few minutes of history, so on the next run expect the Voltway DROP after the attack (Step 7's line).
6. Re-arm tab 6: `22-attack.sql` pasted in, Name `card-auth-attack`, not run.

The Act 1 tabs keep the attack minute and the FreshFields hole in their history for the next 4 hours. Only the morning-of setup (new topics) clears them.

## 6. Teardown (do only)

1. Delete every statement on `card-auth-pool`. **Run in:** terminal, for the FlinkStatements:
   ```bash
   kubectl delete -f k8s/06-detector.yaml -f k8s/05-generators.yaml -f k8s/04-sources.yaml --ignore-not-found
   ```
   **Run in:** CMF UI, for the rest: stop and delete `card-auth-attack` and the ad-hoc queries. Deleting `04-sources.yaml` doesn't drop the tables; step 2 does.
2. Drop the datagen tables while the pool still exists, one statement at a time. **Run in:** CMF UI, catalog `_env_prod`, database `default`, pool `card-auth-pool`.
   ```sql
   DROP TABLE IF EXISTS `_env_prod`.`default`.`card_auth_ticks_main`;
   DROP TABLE IF EXISTS `_env_prod`.`default`.`card_auth_ticks_ff_main`;
   DROP TABLE IF EXISTS `_env_prod`.`default`.`card_auth_ticks_ff_trickle`;
   DROP TABLE IF EXISTS `_env_prod`.`default`.`card_auth_ticks_attack`;
   ```
   Then delete the four COMPLETED `DROP` statements from the statement list.
3. Delete the Kubernetes objects. **Run in:** terminal.
   ```bash
   kubectl delete -f k8s/03-compute-pool.yaml -f k8s/02-schemas.yaml -f k8s/01-topics.yaml
   ```
   Not managing topics with CFK? Delete the pool here, and the two topics and their `<topic>-value` subjects yourself.
4. Check that nothing is left: `kubectl -n flink get kafkatopic,schema,flinkstatement,flinkcomputepool,configmap | grep card-auth` prints nothing, and the Schema Registry has no `card_auth.*` subjects.

## 7. Known limits

Measured on the one cluster this has run on in December 2026, unless it says otherwise. Clock times are US Central; timestamps are UTC. Your model server and pool may differ, especially on TTM throughput:

- **A statement's status trails its job by about 10 seconds.** The job itself starts within seconds: the attack's first SPIKE window began at 01:11:10 UTC, the same second as the statement's START (01:11:10.570Z). That needs the Flink Kubernetes Operator's `kubernetes.operator.reconcile.interval` at 10 seconds: at the 1-minute default the lag is about 60 seconds. At 10 seconds, a test statement went from Submit to RUNNING in 11 seconds.
- TTM scores **about 19 calls a second** (one statement, synchronous calls, so about 53 ms each). The detector needs 1.4 a second. The Act 1 forecast's first fill is one call per merchant per minute of history: about 1,700 calls, or **about 90 seconds**, over 4 hours.
- The detector's watermark trails the clock by 5-10 seconds (Flink UI, which refreshes about every 10 seconds). With the 5-second window and the 2-second checkpoint, that puts the expected catch at about 10-20 seconds after the first attack row.
- Catch time measured in rehearsal: *[seconds from first attack row to alert]*.
- Forecast band, first 24 minutes of history: 2 of 4 next-minute counts landed inside, and one band collapsed to 571-573. The Act 1 say-line doesn't claim coverage. Recheck with a few hours of history: *[coverage]*.
- Longest continuous detector run tested: about 3 hours 10 minutes (4:02pm to 7:12pm CT, no restarts), and it caught the attack at the end of it. Started at 8:10am for a demo about 3.5 hours later, it runs that long before the attack.
- The attack raised **two** SPIKE rows in both rehearsals, out of nine attack windows; after that the band had widened past the 2x rule. Second rehearsal: expected ~607, saw ~4,140, ticket $32.79 (a partial window), then expected ~1,194, saw ~9,612, ticket $16.53.
- Severity rule: SPIKE at 2.0 x upper bound and count >= 30; DROP at 0.5 x lower bound with lower bound >= 40. **No false alerts** in about 3 hours of quiet traffic (4:02pm to 7:11pm CT, rehearsal offset -4, so simulated noon to 3pm).
- A DROP for Voltway after the attack depends on how much history the detector has. With about 3 hours (first rehearsal): **none**. With a detector started minutes before the attack (second rehearsal): **one**, about a minute after the burst, expected ~3,836, saw ~540. On the day the detector has about 3.5 hours, so it's unlikely, and Step 7 has the line if it lands.
