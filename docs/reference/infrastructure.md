# Infrastructure

Terraform under `infra/`, one folder per layer, each with its own state in the S3 bucket
`reactor-337903911763-us-east-2-an` (key `<layer>/terraform.tfstate`, S3 lockfile). Everything
runs in us-east-2.

## Layers

| Layer | Holds | Lifetime |
|---|---|---|
| `bootstrap` | The state bucket | Permanent |
| `persistent` | ECR repository, budget, the `play.reactor-game.dev` Route 53 zone and its Cloudflare delegation, the RDS master password and `SECRET_KEY_BASE` in SSM | Permanent; cheap at rest |
| `confluent` | Confluent Cloud environment, cluster, topics, service accounts, ACLs; the broker address and each principal's API key in SSM | Permanent |
| `ephemeral` | VPC, NAT, RDS and its host in SSM, EKS cluster and node group, ACM certificate, ALB and its target group | Applied at the start of a session, destroyed at the end |
| `platform` | What runs inside the cluster: the AWS Load Balancer Controller and External Secrets Operator, each with its IAM role and Pod Identity association | Applied after `ephemeral`, destroyed before it |

**Apply in that order, destroy in reverse.** A later layer reads an earlier one at plan time:
`ephemeral` looks up the Route 53 zone and opens the SSM password as an ephemeral resource, and
`platform` configures its Helm provider from `data "aws_eks_cluster"`. A `platform` plan with no
cluster fails, so destroying `ephemeral` first leaves `platform` unable to destroy and its state
pointing at a cluster that no longer exists.

`platform` talks to the Kubernetes API, whose public endpoint admits only `admin_cidrs`; a
changed home IP blocks it as it blocks `kubectl`.

## Credentials

- **AWS:** `aws login`. No keys on disk.
- **Cloudflare** (`persistent`): `CLOUDFLARE_API_TOKEN` from `.env.cloudflare`.
- **Confluent** (`confluent`): `CONFLUENT_CLOUD_API_KEY` and `CONFLUENT_CLOUD_API_SECRET` from
  `.env.confluent`.

The env files are git-ignored and mode `600`. Load both with `setup_env.sh` at the repo root
before planning or applying `persistent` or `confluent`:

```sh
source ./setup_env.sh                                        # this shell, until it exits
(source ./setup_env.sh && cd infra/confluent && terraform apply)   # one command only
```

**Source it; never run it.** Executed as `./setup_env.sh`, it exports into a child shell that
exits at once, and `terraform` then fails for want of the provider credentials. It prints which
files it loaded and never their contents. Sourced into the terminal, the variables are inherited
by every later command there; the subshell form scopes them to the one command.

## Spend controls

Two separate mechanisms watch spend, and only one acts:

- **The budget** (`aws_budgets_budget.reactor_monthly` in `persistent`) only sends email.
- **The project spend limit** (AWS Settings → Billing) enforces. Its early controls act on an
  estimate that treats whatever is running now as running all month, so an `ephemeral` stack
  left up during the estimate can trip them on a few dollars of real spend. About 7 days before
  the projected limit, an AWS-managed SCP blocks new launches; about 5 and 4 days before, it
  pauses idle resources and then the top cost drivers, RDS and EC2 included. At the limit, the
  whole project is paused.

Symptoms: `AccessDenied` on a create that worked before means the launch block; an RDS
instance or node stopped mid-session means a pause. Raise the limit in AWS Settings; paused
resources may need restarting by hand.

## Images

```sh
make push    # builds linux/arm64 and pushes reactor:git-<short sha of HEAD> to ECR
```

- **A tag names the commit it was built from.** `make push` refuses a working tree that
  `git status --porcelain` shows as dirty, and the ECR repository's tags are immutable, so a tag
  can never come to mean a different build.
- **`.dockerignore` is the only filter on what reaches the image.** The Dockerfile copies the
  whole build context, and the dirty-tree check sees only what git sees, so a file git ignores
  goes into the image unless `.dockerignore` excludes it too. Add to both together.
- **`TAG` has no default in `docker-bake.hcl`.** Running bake directly, without the Makefile,
  fails on an empty tag instead of pushing a `latest` that the immutable repository would then
  pin.
- `AWS_PROFILE` defaults to the `credential_process` profile Docker's ECR credential helper
  uses.

## Kubernetes manifests

`deploy/` is a Kustomize tree: `base/` holds every app object in the `reactor` namespace, and
`overlays/production/` sets the image tag. The cluster-wide `ClusterSecretStore` lives with the
layer whose IAM role it depends on, in `infra/platform/external_secrets/`.

| Workload | Kind | Command | Notes |
|---|---|---|---|
| `web` | Deployment, 2 replicas | `./bin/thrust ./bin/rails server`, port 80 | Behind the Service and `TargetGroupBinding`; startup, readiness and liveness probes on `/up`; `preStop` sleep |
| `match-runner` | Deployment, 1 replica, `Recreate` | `bin/match_runner` | No CPU limit; no probe yet |
| `events` | Deployment, 1 replica | `karafka server` | Liveness on Karafka's listener, `:3000` |
| `db-prepare-job` | Job, `ttlSecondsAfterFinished: 300` | `rails db:prepare` | The only process that migrates |

A release: commit, `make push`, set `newTag` in `deploy/overlays/production/kustomization.yaml`
to the pushed tag, then apply as in the session steps below.

- **Each command bypasses the image's entrypoint.** `bin/docker-entrypoint` runs `db:prepare`
  before any `rails server`; giving each container its own `command` keeps migrations in the Job.
- **Every Deployment waits for migrations.** An init container runs
  `rails db:abort_if_pending_migrations`, which fails until the Job has migrated, and the kubelet
  retries it with backoff (10s doubling to 300s). On a release with a new migration, pods show
  `Init:CrashLoopBackOff` until then, and can start up to one backoff interval after the
  migration ends. The cache, queue and cable databases load schema files rather than migrating,
  so the check is meaningful for the primary database only.
- **Old pods serve the new schema.** A rolling update keeps the previous pods running until new
  ones are Ready, so a migration must work with the code already deployed: add before use,
  remove after disuse.
- **A Job's pod template is immutable.** Applying a new image tag within five minutes of the last
  Job finishing fails; `kubectl delete job db-prepare-job -n reactor` and apply again.
- **A booting web pod logs `Startup probe failed: … 502`.** Thruster opens port 80 before Puma
  is listening behind it; the startup probe allows two minutes of that.
- **`terminationGracePeriodSeconds` includes the `preStop` time.** Only `web` has a `preStop`
  sleep, to let the load balancer deregister it; the others need their whole grace period for
  their own shutdown.
- **The `reactor` namespace carries `elbv2.k8s.aws/pod-readiness-gate-inject: enabled`.** The
  Load Balancer Controller then holds a new web pod un-Ready until its target is healthy in the
  target group, so a rollout never removes the last serving target. It injects the gate only
  when the pod is created, and only if a `TargetGroupBinding` for its Service already exists;
  `kubectl get pods -n reactor -o wide` shows it in the `READINESS GATES` column.
- **The overlay's `sortOptions` apply the ExternalSecrets, Service and `TargetGroupBinding`
  before the workloads.** Kustomize otherwise sorts custom resources last, after the pods that
  depend on them. Only the kustomization being built honours `sortOptions`, so it lives in the
  overlay, not the base.
- Check a change offline with
  `kubectl kustomize deploy/overlays/production | kubeconform -strict -summary` (plus the CRD
  catalog `-schema-location`); a server dry run additionally needs the cluster up. Neither
  resolves references from a pod to Secrets or ConfigMaps — the kubelet does, when the pod starts.

## A play session

```sh
# start
(cd infra/ephemeral && terraform apply)
(cd infra/platform && terraform apply)
aws eks update-kubeconfig --name reactor
kubectl apply -f infra/platform/external_secrets/
kubectl apply -f deploy/base/namespace.yaml
kubectl apply -k deploy/overlays/production --dry-run=server
kubectl apply -k deploy/overlays/production

# end
kubectl delete -k deploy/overlays/production
kubectl delete -f infra/platform/external_secrets/
(cd infra/platform && terraform destroy)
(cd infra/ephemeral && terraform destroy)
```

- **The namespace exists before the dry run.** A server dry run admits each object and stores
  none, so the `reactor` namespace it admits is still missing when the objects inside it are
  checked.
- **`update-kubeconfig` every session.** Each cluster has a new API endpoint and CA, so the
  previous session's kubeconfig entry fails with `no such host`.
- **Workloads reach the ALB through a `TargetGroupBinding`.** The AWS Load Balancer Controller
  (installed by `platform`) registers the ready pod IPs behind the bound Service into
  `reactor-eks-lb-target-group`, which `ephemeral` owns. The binding names the target group by
  name, so the manifests hold nothing session-specific.
- **The manifests apply only after `platform`.** Their kinds (`TargetGroupBinding`,
  `ClusterSecretStore`, `ExternalSecret`) are CRDs the two Helm charts install, and ESO's
  admission webhook must be ready to accept an `ExternalSecret`; `helm_release` waits for it.
- **`kubectl delete` before `platform destroy`.** A `TargetGroupBinding` and an `ExternalSecret`
  each carry a finalizer their controller clears; with the controller already gone, the
  namespace sticks in `Terminating`. `kubectl delete` waits for finalizers, so let it return.

**The very first session needs `-var="restore_rds_snapshot=false"` on every command,
`destroy` included.** The `aws_db_snapshot` data source is read on every plan, and with no
snapshot yet it fails. After the first destroy there is always a snapshot, and the default
`true` applies.

### How the database survives

1. `destroy` takes a final snapshot named `reactor-db-YYYYMMDD-hhmm`. The timestamp comes from
   `time_static.restore_point`, created once per session, so each name is unique.
2. The next `apply` looks up the newest manual snapshot of `reactor-db` and restores from it.
3. `snapshot_identifier` is in `ignore_changes`, so a snapshot taken mid-session never forces
   a replacement of the running instance.

The instance carries `RestoredAt` and `SourceSnapshot` tags recording where it came from.

### Rules

- **A `-/+` on `aws_db_instance` in a plan means stop.** A replacement takes a final snapshot
  of the live data, then creates the new instance from the snapshot chosen at plan time — the
  previous session's — so the live session's writes are not in the new instance. The final
  name is also unchanged, so the end-of-session `destroy` then fails on a duplicate snapshot
  name. To rebuild the database, `destroy` and `apply` instead; the new apply restores the
  newest snapshot.
- **`restore_rds_snapshot=false` after the first session discards all progression.** It
  creates an empty database whose final snapshot becomes the newest, and the next session
  restores that.

### Snapshots

The final snapshots are the only `ephemeral` artefact that outlives `destroy`. No state owns
them, they carry no tags, and they are billed as backup storage while no instance exists.
Pruning is manual:

```sh
aws rds describe-db-snapshots --snapshot-type manual --db-instance-identifier reactor-db \
  --query 'DBSnapshots[].[DBSnapshotIdentifier,SnapshotCreateTime,FullSnapshotSizeInBytes]' --output table
aws rds delete-db-snapshot --db-snapshot-identifier <old-identifier>
```

Never delete the newest: it is the next session's database.

## Teardown check

After `destroy`, confirm nothing is still billing:

1. `terraform state list` prints nothing.
2. List candidates by tag:
   `aws resourcegroupstaggingapi get-resources --tag-filters Key=layer,Values=ephemeral,platform`.
   The tagging index lags behind the services and can list resources that are already gone, so
   this is a list of candidates, not an answer.
3. Confirm each candidate with its own service's describe call (`aws ec2 describe-subnets
   --subnet-ids …`, `aws ec2 describe-nat-gateways --nat-gateway-ids …`, and so on). A
   `NotFound` error, or a NAT gateway in state `deleted`, means it is gone.
4. Check the two that bill while orphaned and can be created outside Terraform:
   `aws ec2 describe-addresses` (unattached Elastic IPs) and
   `aws ec2 describe-network-interfaces`.

Expected to remain: the manual snapshots above, and the Region's default VPC
(`172.31.0.0/16`, `IsDefault: true`) with its `default` security group. AWS creates those
with the account; they are free and belong to no layer.

## Runtime configuration

Each value the app needs from the infrastructure is an SSM parameter under
`/reactor/production/`, written by the layer that owns the thing it describes. External Secrets
Operator copies them into Kubernetes Secrets in the `reactor` namespace, one `ExternalSecret`
per Secret in `deploy/base/secrets/`. A workload takes a Secret with `envFrom`, so each key
arrives as an environment variable.

Snapshot; `kubectl get externalsecret -n reactor` and
`aws ssm describe-parameters --parameter-filters Key=Name,Option=BeginsWith,Values=/reactor/production/ --query 'Parameters[].Name'`
are the truth.

| Secret | Keys | Written by |
|---|---|---|
| `db-postgres` | `PGHOST`, `PGPASSWORD` | `ephemeral`, `persistent` |
| `rails-secret-key-base` | `SECRET_KEY_BASE` | `persistent` |
| `web-kafka`, `match-runner-kafka`, `events-kafka` | `KAFKA_BROKERS`, `KAFKA_API_KEY`, `KAFKA_API_SECRET` | `confluent` |

- **One Kafka Secret per process.** Each workload mounts only its own principal's key, so a
  leaked key is bounded by that principal's ACLs.
- **ESO's role reads `parameter/reactor/production/*` and nothing else.** SecureStrings use the
  `aws/ssm` key, whose policy allows decryption to every principal in the account, so the role
  needs no KMS statement.
- **A running container never sees a new value.** ESO re-reads SSM every `refreshInterval`
  (1h), but environment variables are fixed when a container starts; restart the workload.
- **Only `web` and the Job get the real `SECRET_KEY_BASE`.** The runner and events neither sign
  nor encrypt, so they get `SECRET_KEY_BASE_DUMMY=1` from the `secret-key-dummy-config`
  ConfigMap.
- Settings that depend on no layer (`PGUSER`, `PGSSLMODE`, `RAILS_LOG_LEVEL`) are in
  `deploy/base/rails_app_config.properties`, which Kustomize generates into the `rails-config`
  ConfigMap. `PGDATABASE` is not set: `config/database.yml` names each database.

## The RDS master password

`persistent` generates it from an ephemeral `random_password` and writes it to the SSM
SecureString `/reactor/production/rds/master_password` with `value_wo`. `ephemeral` opens that
parameter as an ephemeral resource and passes it to `password_wo`. Both arguments are
write-only, so the password is in neither state file.

Every create sets the password from SSM, restores included: the provider follows
`RestoreDBInstanceFromDBSnapshot` with a `ModifyDBInstance` carrying the master password, so
the password stored in the snapshot never survives into a new session.

### Rotating it

1. In `infra/persistent`, increment `value_wo_version` on `aws_ssm_parameter.rds_key` and apply.
   SSM now holds a new password.
2. **If the `ephemeral` layer is down**, stop here: the next `apply` sets the new password.
   **If it is up**, increment `password_wo_version` on `aws_db_instance.reactor` and apply; the
   running database has the old password until you do. Running pods keep the old one too,
   until ESO refreshes `reactor-db` and they restart.

A version argument is the only thing Terraform can diff for a write-only value, so a running
instance's password changes only when its version does.
