# Catching a card-testing attack, live

A 45-minute live demo of `AI_FORECAST` and `AI_DETECT_ANOMALIES` (preview) on Confluent Platform for Apache Flink. Synthetic card authorizations for seven merchants stream through Kafka. You fire a card-testing attack and a SPIKE alert lands in seconds, then a big merchant goes quiet and a DROP alert lands. One pretrained model (TTM), one `PARTITION BY merchant_name`, no training.

The full talk track is in [`presenter-script.md`](presenter-script.md), and the same runbook as slides is in [`presenter-script.html`](presenter-script.html) (arrow keys).

## Prerequisites

- **AI functions set up** by following [Set Up AI Functions in Confluent Manager for Apache Flink](https://docs.confluent.io/cp-flink/current/jobs/sql-statements/ai/set-up-ai-functions.html):
  - the TTM model server is running;
  - `AI_FORECAST` and `AI_DETECT_ANOMALIES` are registered in `_env_prod`.`default`;
  - `ai.models.ttm.endpoint` is set in both the `interactive` and `detached` statement defaults.

  This kit uses that page's names: environment `prod`, namespace `flink`.
- **CMF and CFK:** CMF 2.5.0 or later, and CFK 3.3.0 or later with `enableCMFDay2Ops=true` and `enableFlinkSQL=true`. You also need a `CMFRestClass` and a CFK `FlinkEnvironment` named `prod`. If you created the environment with the CLI alone, create the `FlinkEnvironment` object too.
- **Kafka:** a CMF Kafka catalog and database (`kafka-cat`, `kafka-db`) over Kafka with Schema Registry, plus CFK `KafkaRestClass` and `SchemaRegistry` objects.
- **Capacity:** about 9 CPU and 18 GiB free for the compute pool.
- **Recommended:** `kubernetes.operator.reconcile.interval` set to `10 s` in the Flink Kubernetes Operator's Helm values. It's an operator setting, not a CMF, compute pool or statement property. At the 1-minute default, statement status lags by about a minute. Add this to the operator release's values file:

  ```yaml
  defaultConfiguration:
    create: true
    append: true   # keep the chart's other defaults
    flink-conf.yaml: |+
      kubernetes.operator.reconcile.interval: 10 s
  ```

  Then apply it and restart the operator. Use your release name and namespace, and keep the chart version you run now (`helm list -n <operator-namespace>`), or the upgrade also moves the operator to the newest chart:

  ```bash
  helm upgrade cp-flink-kubernetes-operator confluentinc/flink-kubernetes-operator \
    -n <operator-namespace> --version <current-chart-version> --reuse-values -f values.yaml
  kubectl -n <operator-namespace> rollout restart deployment/flink-kubernetes-operator
  ```

## Before you start

### Presentation materials

| File | What it is |
|---|---|
| [`presenter-script.md`](presenter-script.md) | The full talk track and runbook |
| [`presenter-script.html`](presenter-script.html) | The same runbook as slides, with notes under each slide (arrow keys) |
| [`RUN_ON_CPF_DEMO_ENV.md`](RUN_ON_CPF_DEMO_ENV.md) | Changes to run the kit on Engineering's CP Flink demo environment |

### The names this kit uses

Edit them in `k8s/` and `sql/` if yours differ. To find them all: `grep -rn -e EDIT -e _env_prod -e kafka-cat -e 'namespace: flink' -e '3600 + 86400' k8s sql`.

| Example | What it is |
|---|---|
| `prod`, `_env_prod`, `default` | The CMF environment the AI functions were set up in, its catalog and database |
| `kafka-cat`, `kafka-db` | The CMF Kafka catalog and database |
| `flink` | The namespace for the demo's CFK objects |
| `default`, `schemaregistry`, `confluent` | Your `KafkaRestClass`, `SchemaRegistry` and `CMFRestClass`, and their namespace |
| `card-auth-pool` | The demo's compute pool. Its pods run in the environment's namespace |
| `(0 - 6)` | The generators' clock (see [The clock](#the-clock-0---6)) |

Every statement runs with catalog `_env_prod`, database `default`, on pool `card-auth-pool`. The AI functions need that as the **current** catalog and database.

### Two ways statements start

- **`kubectl` only:** `k8s/04-sources.yaml` (the datagen tables), `05-generators.yaml` and `06-detector.yaml` are FlinkStatement resources. Never start, stop or delete them in the CMF UI.
- **Pasted into the CMF UI:** the SELECTs in `sql/`, and the attack (`sql/22-attack.sql`, named `card-auth-attack`).

**Status:** tested end to end on one cluster in December 2026. Act 3's `kubectl delete` and Reset haven't been run with the FlinkStatement resources yet.

## Morning-of setup

### Timing

| When | What |
|---|---|
| First time only | `kubectl apply -f k8s/01-topics.yaml -f k8s/02-schemas.yaml -f k8s/03-compute-pool.yaml` |
| 4 hours before (20 minutes minimum) | Fresh topics, then start the generators |
| 8:10am CT or later | Start the detector, then watch the alerts for 10 quiet minutes |
| 5 minutes before | Open the six tabs |
| 9am-5pm CT | The demo itself |

Don't run the attack or Act 3 after the morning setup: both stay in the Act 1 history for hours.

### The clock `(0 - 6)`

`k8s/05-generators.yaml` holds the clock three times, once per generator. Change all three together.

- **First number:** the rehearsal offset. `0` on the day; `-4` makes 3-6pm behave like 11am-2pm.
- **Second part:** the UTC offset. `- 6` for CST (first Sunday in November to second Sunday in March), `- 5` for CDT. For another zone use its offset, such as `(0 + 1)`, and read "CT" as your zone.
- **Applying a change:** a statement's SQL can't change once its resource exists, so delete and re-apply the file, before the detector starts: `kubectl delete -f k8s/05-generators.yaml && kubectl apply -f k8s/05-generators.yaml`.

### Steps

#### 1-3. Clear the pool, fresh topics

```bash
kubectl delete -f k8s/06-detector.yaml -f k8s/05-generators.yaml --ignore-not-found
kubectl delete -f k8s/02-schemas.yaml -f k8s/01-topics.yaml --ignore-not-found
kubectl apply  -f k8s/01-topics.yaml  -f k8s/02-schemas.yaml
kubectl get pods -A | grep card-auth-pool   # 1 JobManager, 4 TaskManagers
```

Also delete `card-auth-attack` and any ad-hoc queries in the CMF UI. Leave the `card-auth-src-*` statements.

#### 4-6. Clock, tables, generators

```bash
grep -n '3600 + 86400' k8s/05-generators.yaml   # (0 - 6) three times
kubectl apply -f k8s/04-sources.yaml            # four statements reach COMPLETED
kubectl apply -f k8s/05-generators.yaml
```

Check that the generators show RUNNING in the CMF UI. `kubectl get flinkstatement` can show `PENDING` for a running statement.

#### 7. Check the rates

After 10 minutes, count authorizations per merchant per minute in the CMF UI (the query is in the script). Each should be within 15% of:

| Merchant | Before 8am | 9am | 10am | Noon |
|---|---|---|---|---|
| Voltway Electronics | ~120 | ~310 | ~430 | ~580 |
| ByteCart Online | ~100 | ~260 | ~360 | ~490 |
| Skyline Air | ~60 | ~155 | ~210 | ~290 |
| Harbor Grocers | ~27 | ~465 | ~640 | ~870 |
| RoadStar Fuel | ~21 | ~365 | ~500 | ~680 |
| FreshFields Market | ~36 | ~620 | ~855 | ~1,160 |
| Copper Kettle Bistro | ~12 | ~80 | ~100 | ~400 |

#### 8-9. Start the detector, then prove it's quiet

At 8:10am CT or later, run `kubectl apply -f k8s/06-detector.yaml`. Then keep `sql/21-alerts-tail.sql` open for 10 minutes. Any row means the thresholds need tuning.

## Pre-demo checklist

- [ ] Generators (running 20+ minutes) and `card-auth-detector` are RUNNING.
- [ ] It's 9am-5pm CT, and every generator shows `(0 - 6)`.
- [ ] No `card-auth-attack` exists, and nothing else is running on the pool (9 statements on stage, 16 slots).
- [ ] A terminal has Act 3's command typed in, not run: `kubectl -n flink delete flinkstatement card-auth-gen-freshfields-main`.

### The six tabs

Log in fresh. Every tab uses catalog `_env_prod`, database `default`, pool `card-auth-pool`. Start the queries 5+ minutes before you go on.

| Tab | Contents | State |
|---|---|---|
| 1. Peek | `sql/10-act1-peek.sql` | Running |
| 2. Volume | `sql/11-act1-volume-1min.sql` | Running |
| 3. Forecast | `sql/12-act1-forecast.sql` | Running |
| 4. Detector | the `card-auth-detector` statement page | RUNNING |
| 5. Alerts | `sql/21-alerts-tail.sql` | Running, empty |
| 6. Attack | `sql/22-attack.sql`, Name `card-auth-attack` | **Not run** |

## The demo

### Order of operations

| Minutes | Segment | You do |
|---|---|---|
| 0-5 | Framing | Talk (tab 1) |
| 5-12 | Act 1: the planning view | Tabs 1-3 |
| 12-25 | Act 2: the attack | **Run** tab 6 |
| 25-32 | Act 3: the silent merchant | **Delete** FreshFields' generator from the terminal |
| 32-38 | Close | Talk (tab 5) |
| 38-45 | Q&A | Leave FreshFields stopped |

### Framing

Corvane Card (a made-up company, so use the room's) issues cards and processes payments for thousands of merchants, so it sees both bad days: fraud and outages. One pipeline catches both, live, with a pretrained model.

### Act 1: the planning view

#### Steps 1-2: the live feed

On tab 1, seven merchants keep business hours. On tab 2, the same stream per merchant per minute: each has its own rhythm, so one fixed threshold doesn't work.

#### Step 3: `AI_FORECAST`

On tab 3, one call with `PARTITION BY merchant_name` gives every merchant its own 30-minute forecast. Filter to Voltway: the band is a probability, not a promise.

### Act 2: the attack

#### Steps 4-5: the detector

Show tab 4's `AI_DETECT_ANOMALIES` and the `CASE` rule: more than double the top of the band, or less than half the bottom. Then tab 5: empty, so nothing is crying wolf.

#### Step 6: the attack

Explain card testing, then run tab 6: 150 authorizations a second for 45 seconds, at $0.50-$2.00. Switch to tab 5. Expect two SPIKE rows in 10-20 seconds, with volume up and ticket size down.

#### Step 7: the burst ends

The attack completes on its own, and no one set a Voltway threshold. A Voltway DROP a minute later is the model noticing the attack stopped.

### Act 3: the silent merchant

Press Enter on the typed `kubectl delete`; never stop it from the CMF UI. The trickle keeps FreshFields above zero, and a DROP lands, expected about 1,100 a minute and seeing about 60. Leave it stopped until Reset.

### Close

One `PARTITION BY`, a pretrained model, and your rule deciding who gets paged, all in Flink SQL. Say it plainly: the AI functions are a preview feature, and their interfaces might change in future releases.

## If something goes wrong

| If | Do |
|---|---|
| Catalog or `CREATE TABLE` permission error | Set catalog `_env_prod`, database `default`, and re-run |
| No alert 30 s after Run | Check the detector and free slots (`kubectl get pods -A \| grep card-auth-pool`), then show tab 1's flood of $1-2 rows |
| A tab stops updating | Log in again and re-run its file |
| Detector FAILED | `kubectl delete -f k8s/06-detector.yaml`, then `apply` it again (wait 4 minutes after an attack first) |
| A false alert | "That's the rule threshold talking", then carry on |

## Reset

```bash
kubectl delete -f k8s/06-detector.yaml
kubectl apply  -f k8s/05-generators.yaml   # recreates only FreshFields' main generator
# wait at least 4 minutes after the last incident
kubectl apply  -f k8s/06-detector.yaml
```

Delete the completed `card-auth-attack` in the CMF UI. Wait 5 quiet minutes, then re-arm tab 6. The file must keep the same clock the running generators use.

## Teardown

```bash
kubectl delete -f k8s/06-detector.yaml -f k8s/05-generators.yaml -f k8s/04-sources.yaml --ignore-not-found
```

Next, run the four `DROP TABLE` statements from the script in the CMF UI, one at a time, while the pool still exists. Then:

```bash
kubectl delete -f k8s/03-compute-pool.yaml -f k8s/02-schemas.yaml -f k8s/01-topics.yaml
```

## Known limits

- Measured on one cluster: about 19 TTM calls a second, where the detector needs 1.4, and no false alerts in about 3 hours of quiet traffic. The expected catch is 10-20 s after the first attack row.
- The attack raised two SPIKE rows in both rehearsals.
- Not measured yet: catch time, forecast band coverage, Act 3, and Reset.
