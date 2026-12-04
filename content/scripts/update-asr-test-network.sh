#!/usr/bin/env bash
# Actualiza solamente la VNet de Test Failover. Azure Cloud Shell / Bash.
# Ejecutar en subshell para que pegar el contenido no cierre ni altere la shell interactiva.
(
set -uo pipefail

SUBSCRIPTION_ID="<subscriptionId>"
VAULT_NAME="<vaultName>"
VAULT_RG="<vaultResourceGroup>"
VM_NAMES="<vmNames>"
TEST_NETWORK_NAME="<testNetworkName>"
TEST_NETWORK_RG="<testNetworkResourceGroup>"
NETWORK_LOCATION="<networkLocation>"
DRY_RUN="<dryRun>"
POLL_SECONDS="<pollSeconds>"
TIMEOUT_MINUTES="<timeoutMinutes>"

# Admite tanto sustitucion por el programa como ejecucion directa con defaults.
normalize() { local v="$1" d="$2"; if [[ "$v" == \<*\> ]]; then printf '%s' "$d"; else printf '%s' "$v"; fi; }
SUBSCRIPTION_ID=$(normalize "$SUBSCRIPTION_ID" '')
VAULT_NAME=$(normalize "$VAULT_NAME" ms-eastus-adm-rsv-asr-01)
VAULT_RG=$(normalize "$VAULT_RG" '')
VM_NAMES=$(normalize "$VM_NAMES" '')
TEST_NETWORK_NAME=$(normalize "$TEST_NETWORK_NAME" ms-westus-spoke-testfailover-vnet)
TEST_NETWORK_RG=$(normalize "$TEST_NETWORK_RG" '')
NETWORK_LOCATION=$(normalize "$NETWORK_LOCATION" westus)
DRY_RUN=$(normalize "$DRY_RUN" true); DRY_RUN=${DRY_RUN,,}
POLL_SECONDS=$(normalize "$POLL_SECONDS" 20)
TIMEOUT_MINUTES=$(normalize "$TIMEOUT_MINUTES" 15)
API=2025-08-01
fail() { echo "ERROR: $*" >&2; exit 1; }
for cmd in az jq; do command -v "$cmd" >/dev/null || fail "Falta $cmd."; done
[[ "$DRY_RUN" == true || "$DRY_RUN" == false ]] || fail 'dryRun debe ser true o false.'
[[ "$POLL_SECONDS" =~ ^[1-9][0-9]*$ && "$TIMEOUT_MINUTES" =~ ^[1-9][0-9]*$ ]] || fail 'Intervalo y timeout deben ser enteros positivos.'
[[ -z "$SUBSCRIPTION_ID" ]] || az account set --subscription "$SUBSCRIPTION_ID"
SUBSCRIPTION_ID=$(az account show --query id -o tsv)
ARM=$(az cloud show --query endpoints.resourceManager -o tsv); ARM=${ARM%/}
RUN_DIR=$(mktemp -d "./asr-test-network-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
echo "Evidencias locales: $RUN_DIR"

# Colecciones ARM paginadas. Un error de inventario detiene todo antes del cambio.
collection() {
  local url="$1" file="$2" page
  printf '[]' > "$file"
  while [[ -n "$url" ]]; do
    page=$(az rest --method get --url "$url" -o json) || return 1
    jq -e '.value | type == "array"' <<< "$page" >/dev/null || return 1
    jq --argjson p "$page" '. + $p.value' "$file" > "$file.tmp"
    mv "$file.tmp" "$file"
    url=$(jq -r '.nextLink // empty' <<< "$page")
  done
}

az resource list --resource-type Microsoft.RecoveryServices/vaults -o json > "$RUN_DIR/vaults.json"
jq --arg n "$VAULT_NAME" --arg g "$VAULT_RG" '[.[] | select((.name|ascii_downcase)==($n|ascii_downcase)) | select($g=="" or (.resourceGroup|ascii_downcase)==($g|ascii_downcase))]' "$RUN_DIR/vaults.json" > "$RUN_DIR/vault-match.json"
[[ $(jq length "$RUN_DIR/vault-match.json") == 1 ]] || fail 'Vault inexistente o ambiguo. Indica vaultResourceGroup.'
VAULT_ID=$(jq -r '.[0].id' "$RUN_DIR/vault-match.json")
az network vnet list -o json > "$RUN_DIR/vnets.json"
jq --arg n "$TEST_NETWORK_NAME" --arg g "$TEST_NETWORK_RG" --arg l "$NETWORK_LOCATION" '[.[] | select((.name|ascii_downcase)==($n|ascii_downcase)) | select($g=="" or (.resourceGroup|ascii_downcase)==($g|ascii_downcase)) | select($l=="" or (.location|ascii_downcase)==($l|ascii_downcase))]' "$RUN_DIR/vnets.json" > "$RUN_DIR/network-match.json"
[[ $(jq length "$RUN_DIR/network-match.json") == 1 ]] || fail 'VNet inexistente o ambigua. Revisa region y testNetworkResourceGroup.'
NETWORK_ID=$(jq -r '.[0].id' "$RUN_DIR/network-match.json")
echo "Suscripcion: $SUBSCRIPTION_ID | Vault: $VAULT_NAME"
echo "VNet destino: $NETWORK_ID | Simulacion: $DRY_RUN"
echo 'AVISO: se conservan subredes e IP de prueba. Este script NO valida aislamiento de red.'

collection "$ARM$VAULT_ID/replicationProtectedItems?api-version=$API" "$RUN_DIR/inventory.json"
jq --arg names "$VM_NAMES" '
 ($names|split(",")|map(gsub("^\\s+|\\s+$";"")|ascii_downcase)|map(select(length>0))) as $wanted |
 [.[] | select((.properties.friendlyName // .name | ascii_downcase) as $n | (($wanted|length)==0 or (($wanted|index($n))!=null)))]
' "$RUN_DIR/inventory.json" > "$RUN_DIR/selected.json"
COUNT=$(jq length "$RUN_DIR/selected.json")
[[ "$COUNT" -gt 0 ]] || fail 'No hay instancias seleccionadas.'
# No omitir silenciosamente nombres mal escritos.
if [[ -n "${VM_NAMES// /}" ]]; then
  MISSING=$(jq -r --arg names "$VM_NAMES" '([.[].properties.friendlyName|ascii_downcase]) as $found | $names|split(",")[]|gsub("^\\s+|\\s+$";"")|select(length>0)|. as $n|select(($found|index($n|ascii_downcase))==null)' "$RUN_DIR/selected.json")
  [[ -z "$MISSING" ]] || fail "VMs no encontradas: $MISSING"
fi
: > "$RUN_DIR/summary.jsonl"
# Lee el campo correcto para cada proveedor; los demas se omiten.
network_of() {
  jq -r ' .properties.providerSpecificDetails | if .instanceType=="InMageRcm" then .testNetworkId // "" else .selectedTfoAzureNetworkId // "" end' "$1"
}
production_of() {
  jq -c '.properties.providerSpecificDetails | {selectedRecoveryAzureNetworkId,targetNetworkId,vmNics,nicDetailsList}' "$1"
}
record() {
  jq -nc --arg vm "$name" --arg old "$old" --arg new "$1" --arg status "$2" --arg detail "$3" --arg id "$id" '{instance:$vm,oldTestNetworkId:$old,newTestNetworkId:$new,status:$status,detail:$detail,id:$id}' >> "$RUN_DIR/summary.jsonl"
}
echo "Instancias seleccionadas: $COUNT (sin filtro: todas las del Vault, no solo westus)."
jq -r '.[] | [.properties.friendlyName,.properties.providerSpecificDetails.instanceType] | @tsv' "$RUN_DIR/selected.json"
if [[ "$DRY_RUN" == false ]]; then
  [[ -t 0 ]] || fail 'La ejecucion real requiere terminal interactiva para confirmar.'
  read -r -p "Escribe APLICAR para procesar $COUNT instancias: " confirm
  [[ "$confirm" == APLICAR ]] || fail 'Cancelado. No se realizaron cambios.'
fi

index=0
while IFS= read -r item; do
  index=$((index+1))
  id=$(jq -r .id <<< "$item")
  name=$(jq -r '.properties.friendlyName // .name' <<< "$item")
  prefix="$RUN_DIR/item-$(printf '%03d' "$index")"
  url="$ARM$id?api-version=$API"
  old=''; new=''
  if ! az rest --method get --url "$url" -o json > "$prefix.before.json" 2> "$prefix.error.log"; then
    record '' ERROR_LECTURA 'No se pudo leer configuracion actual.'; continue
  fi
  old=$(network_of "$prefix.before.json")
  provider=$(jq -r '.properties.providerSpecificDetails.instanceType' "$prefix.before.json")
  case "$provider" in
    A2A|InMageAzureV2)
      jq -n --arg p "$provider" --arg net "$NETWORK_ID" '{properties:{providerSpecificDetails:{instanceType:$p},selectedTfoAzureNetworkId:$net}}' > "$prefix.patch.json"
      jq -n --arg p "$provider" --arg net "$old" '{properties:{providerSpecificDetails:{instanceType:$p},selectedTfoAzureNetworkId:(if $net=="" then null else $net end)}}' > "$prefix.rollback.json" ;;
    InMageRcm)
      jq -n --arg net "$NETWORK_ID" '{properties:{providerSpecificDetails:{instanceType:"InMageRcm",testNetworkId:$net}}}' > "$prefix.patch.json"
      jq -n --arg net "$old" '{properties:{providerSpecificDetails:{instanceType:"InMageRcm",testNetworkId:(if $net=="" then null else $net end)}}}' > "$prefix.rollback.json" ;;
    *) record "$old" OMITIDO "Proveedor no soportado: $provider"; continue ;;
  esac
  # Evitar modificar elementos mientras existe otra operacion o prueba activa.
  scenario=$(jq -r '.properties.currentScenario.scenarioName // "None"' "$prefix.before.json")
  tfo=$(jq -r '.properties.testFailoverState // "None"' "$prefix.before.json")
  if [[ "$scenario" != None && -n "$scenario" ]] || [[ "$tfo" != None && -n "$tfo" ]]; then
    record "$old" OMITIDO "Operacion o prueba activa: $scenario / $tfo"; continue
  fi
  if [[ "${old,,}" == "${NETWORK_ID,,}" ]]; then record "$old" SIN_CAMBIO 'Ya configurada.'; continue; fi
  if [[ "$DRY_RUN" == true ]]; then record "$old" SIMULACION "Propuesta: $NETWORK_ID"; continue; fi
  echo "[$index/$COUNT] $name: actualizando VNet de prueba..."
  if ! az rest --method patch --url "$url" --body "@$prefix.patch.json" -o json > "$prefix.response.json" 2> "$prefix.error.log"; then
    # Un error de transporte puede ocurrir despues de aceptar el cambio.
    if az rest --method get --url "$url" -o json > "$prefix.after.json" 2>> "$prefix.error.log"; then
      new=$(network_of "$prefix.after.json")
      record "$new" ERROR_PATCH 'Revisar estado y job antes de reintentar.'
    else record '' ERROR_PATCH 'Estado final desconocido; revisar portal.'; fi
    continue
  fi
  deadline=$((SECONDS + TIMEOUT_MINUTES*60))
  status=TIMEOUT; detail='No se confirmo configuracion en plazo; revisar jobs ASR antes de reintentar.'
  stable=0
  while (( SECONDS < deadline )); do
    if az rest --method get --url "$url" -o json > "$prefix.after.json" 2>> "$prefix.error.log"; then
      new=$(network_of "$prefix.after.json")
      scenario=$(jq -r '.properties.currentScenario.scenarioName // "None"' "$prefix.after.json")
      if [[ "${new,,}" == "${NETWORK_ID,,}" && "$scenario" == None ]]; then
        stable=$((stable+1))
        if ((stable >= 2)); then status=VERIFICADO; detail='VNet persistida e instancia sin escenario activo; consultar jobs para diagnostico.'; break; fi
      else stable=0; fi
    fi
    sleep "$POLL_SECONDS"
  done
  if [[ -s "$prefix.after.json" ]]; then
    if [[ "$(production_of "$prefix.before.json")" != "$(production_of "$prefix.after.json")" ]]; then
      status=REVISAR; detail='Las NIC o campos productivos cambiaron durante la operacion; comparar evidencias. No se revierte automaticamente.'
    fi
  fi
  record "$new" "$status" "$detail"
done < <(jq -c '.[]' "$RUN_DIR/selected.json")

jq -s '.' "$RUN_DIR/summary.jsonl" > "$RUN_DIR/summary.json"
jq -r '(["Instancia","Antigua Test Network ID","Nueva Test Network ID","Estado","Detalle"]|@csv),(.[]|[.instance,.oldTestNetworkId,.newTestNetworkId,.status,.detail]|@csv)' "$RUN_DIR/summary.json" > "$RUN_DIR/summary.csv"
echo; echo 'RESUMEN (SIMULACION muestra configuracion real sin cambios; destino propuesto en Detalle)'
jq -r 'def label: if .=="" then "Sin configurar / desconocida" else split("/")[-1] end; (["Instancia","Antigua Test Network","Nueva Test Network","Estado"]|@tsv),(.[]|[.instance,(.oldTestNetworkId|label),(.newTestNetworkId|label),.status]|@tsv)' "$RUN_DIR/summary.json" > "$RUN_DIR/summary.tsv"
if command -v column >/dev/null; then column -t -s $'\t' "$RUN_DIR/summary.tsv"; else cat "$RUN_DIR/summary.tsv"; fi
echo "Evidencias y resumen CSV: $RUN_DIR"
echo 'VERIFICADO confirma configuracion leida, no salud de replicacion ni resultado de un Test Failover.'
if jq -e 'any(.[]; .status != "VERIFICADO" and .status != "SIN_CAMBIO" and .status != "SIMULACION")' "$RUN_DIR/summary.json" >/dev/null; then exit 2; fi
)
