#!/usr/bin/env bash
#
# verify-org-binding.sh: proves issue 21 end to end on the local stack: an org id that
# rides a v2 wallet registration lands on public.planter.organization_id.
#
# Covers everything after the upload: bulk_tree_upload → bulk-pack-processor →
# bulk-pack-transformer → planter. The S3/SQS hop is deliberately out of scope; the app
# side is covered by UserRepoTest and UploadRequestsSerializationTest.
#
# Usage: ./k3s/verify-org-binding.sh      (needs ./k3s/up.sh transformer processor)
#
set -euo pipefail

CONTEXT="${KUBE_CONTEXT:-k3d-greenstand}"
k() { kubectl --context "$CONTEXT" "$@"; }
psql_tt() { k exec -n data deploy/postgres -- psql -qtAX -U postgres -d treetracker -c "$1"; }
psql_dp() { k exec -n data deploy/postgres -- psql -qtAX -U postgres -d data_pipeline -c "$1"; }

c_grn=$'\033[32m'; c_red=$'\033[31m'; c_off=$'\033[0m'
pass() { echo "${c_grn}✔ $*${c_off}"; }
die()  { echo "${c_red}✖ $*${c_off}" >&2; exit 1; }

RUN="$(date +%s)"
WALLET="org-binding-$RUN@example.com"
KEY="verify-org-binding-$RUN"

k -n bulk-pack-services get deploy/bulk-pack-transformer >/dev/null 2>&1 \
  || die "bulk-pack-transformer is not deployed, run ./k3s/up.sh transformer"

echo "▶ seeding organization entity"
ORG_ID="$(psql_tt "INSERT INTO entity (name, type) VALUES ('Verify Org $RUN', 'o') RETURNING id;" | tr -d '[:space:]')"
[ -n "$ORG_ID" ] || die "could not create an entity row"
echo "  entity.id = $ORG_ID"

echo "▶ queueing a v2 wallet registration carrying organization_id"
psql_dp "INSERT INTO bulk_tree_upload (key, bulk_data) VALUES ('$KEY', '$(cat <<JSON
{"pack_format_version":"2","wallet_registrations":[{
  "id":"$(uuidgen | tr 'A-Z' 'a-z')",
  "wallet":"$WALLET",
  "first_name":"Verify","last_name":"Planter",
  "email":"$WALLET","phone":null,
  "lat":0.0,"lon":0.0,
  "user_photo_url":"https://example.org/photo.jpg",
  "registered_at":"$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "organization_id":$ORG_ID
}]}
JSON
)'::jsonb);" >/dev/null

echo "▶ running the processor"
k -n bulk-pack-services delete job verify-org-binding --ignore-not-found >/dev/null 2>&1
k -n bulk-pack-services create job verify-org-binding --from=cronjob/bulk-pack-processor >/dev/null
k -n bulk-pack-services wait --for=condition=complete job/verify-org-binding --timeout=120s >/dev/null \
  || { k -n bulk-pack-services logs job/verify-org-binding | tail -30; die "processor job did not complete"; }

echo "▶ checking public.planter"
BOUND="$(psql_tt "SELECT COALESCE(organization_id::text, 'NULL') FROM planter WHERE email = '$WALLET';" | tr -d '[:space:]')"
[ -n "$BOUND" ] || die "no planter row was created for $WALLET"
[ "$BOUND" = "$ORG_ID" ] || die "planter.organization_id is $BOUND, expected $ORG_ID"

pass "planter $WALLET bound to organization $ORG_ID"
