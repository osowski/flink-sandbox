# Running on the Engineering CP Flink demo environment

Confluent Engineering's internal CP Flink demo environment uses its own names, and `02-schemas.yaml` can't register schemas in its cluster-internal Schema Registry. Make three changes:

| This kit | Demo environment |
|---|---|
| Environment `prod` | `us-central-dev` |
| `_env_prod`.`default` (AI functions, datagen tables) | `_env_us-central-dev`.`default` |
| `kafka-cat`.`kafka-db` (Kafka topics) | `cp`.`kafka` |
| `k8s/01-topics.yaml`, `k8s/02-schemas.yaml` | Created by hand in Control Center |

The environment comes with `AI_FORECAST` and `AI_DETECT_ANOMALIES` already registered in `_env_us-central-dev`.`default`, so skip Set Up AI Functions. Check that the `create-ai-forecast` and `create-ai-detect-anomalies` statements show COMPLETED in the CMF UI.

## 1. Create the topics in Control Center

Do this for `card_auth.authorizations` and `card_auth.alerts`:

1. Select the cluster, click **Topics**, then **Add a Topic**.
2. Enter the topic name and set the partitions to `1`. The generators share one topic, and the watermark is only safe with a single partition.
3. Click **Customize Settings** and set `cleanup.policy` to `delete` and `retention.ms` to `172800000` (2 days). Click **Save & create**.

## 2. Attach the value schemas

The schemas are the `schema:` blocks in `k8s/02-schemas.yaml`. To print one, ready to paste:

```bash
t=authorizations   # then alerts
awk -v n="card-auth-$t-value-avro-schema" '$0 ~ "name: "n {f=1; next} f && /^---/ {exit} f && /^    / {sub(/^    /, ""); print}' k8s/02-schemas.yaml
```

For each topic:

1. Open the topic, click the **Schema** tab, then **Set a schema**.
2. Choose **Avro**, replace the editor's contents with the printed schema, and click **Create**.

The subject is `<topic>-value`, the name the `cp` catalog looks for.

## 3. Rename the references in `k8s/` and `sql/`

From the kit's root, on a clean checkout:

```bash
perl -pi -e '
  s/(flinkEnvironment:?\s+)prod\b/${1}us-central-dev/;
  s/_env_prod\b/_env_us-central-dev/g;
  s/`kafka-cat`\.`kafka-db`/`cp`.`kafka`/g;
' k8s/03-compute-pool.yaml k8s/04-sources.yaml k8s/05-generators.yaml k8s/06-detector.yaml sql/*.sql

grep -rn -e _env_prod -e kafka-cat -e 'flinkEnvironment: prod' k8s/0[3-6]-*.yaml sql   # no output
```

`perl -pi` behaves the same on macOS and Linux, unlike `sed -i`. The script changes `flinkEnvironment` in all four files, `sql.current-catalog` and every table reference in the statements, and the `Run in:` line in each SQL file. Then check the rest of [The names this kit uses](README.md#the-names-this-kit-uses) (namespace, `CMFRestClass`, pool image) against your environment.

## 4. Run it

Follow [Morning-of setup](README.md#morning-of-setup) and everything after it, with these changes:

- **Every tab and query:** catalog `_env_us-central-dev`, database `default`.
- **Skip `01` and `02`** wherever a command lists them: in the first-time `apply`, in steps 1-3, and in Teardown.
- **Fresh topics (steps 1-3):** delete both topics in Control Center, then repeat sections 1 and 2.
- **Teardown:** delete both topics in Control Center last.
