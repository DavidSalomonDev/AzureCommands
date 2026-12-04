#!/usr/bin/env bash
# Azure Cloud Shell / Bash. Ejecutar: bash update-asr-test-network.sh

(
    set -euo pipefail
    umask 077
    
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
    
    normalize() { if [[ "$1" == \<*\> ]]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }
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
    if [[ -n "$SUBSCRIPTION_ID" ]]; then az account set --subscription "$SUBSCRIPTION_ID" || fail 'No se pudo seleccionar la suscripcion.'; fi
    SUBSCRIPTION_ID=$(az account show --query id -o tsv) || fail 'No se pudo consultar la sesion.'
    ARM=$(az cloud show --query endpoints.resourceManager -o tsv); ARM=${ARM%/}
    RUN_DIR=$(mktemp -d "./asr-test-network-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
    echo "Evidencias locales: $RUN_DIR"
    
    # JSON grandes se leen desde archivos, nunca se pasan mediante --argjson.
    collection() {
        local url="$1" file="$2" page_file="${2}.page" merged_file="${2}.merged"
        printf '[]\n' > "$file" || return 1
        while [[ -n "$url" ]]; do
            if ! az rest --method get --url "$url" -o json > "$page_file"; then
                echo 'ERROR: No se pudo consultar el inventario de Azure.' >&2; return 1
            fi
            if ! jq -e '.value | type == "array"' "$page_file" >/dev/null; then
                echo 'ERROR: Azure devolvio una coleccion no valida.' >&2; return 1
            fi
            if ! jq -s '.[0] + .[1].value' "$file" "$page_file" > "$merged_file"; then
                echo 'ERROR: No se pudo combinar el inventario.' >&2; return 1
            fi
            mv "$merged_file" "$file" || return 1
            url=$(jq -r '.nextLink // empty' "$page_file") || return 1
        done
        rm -f "$page_file" "$merged_file" || return 1
    }
    
    az resource list --resource-type Microsoft.RecoveryServices/vaults -o json > "$RUN_DIR/vaults.json" || fail 'No se pudieron listar los Vaults.'
    jq --arg n "$VAULT_NAME" --arg g "$VAULT_RG" '[.[] | select((.name|ascii_downcase)==($n|ascii_downcase)) | select($g=="" or (.resourceGroup|ascii_downcase)==($g|ascii_downcase))]' "$RUN_DIR/vaults.json" > "$RUN_DIR/vault-match.json"
    [[ $(jq length "$RUN_DIR/vault-match.json") == 1 ]] || fail 'Vault inexistente o ambiguo. Indica vaultResourceGroup.'
    VAULT_ID=$(jq -r '.[0].id' "$RUN_DIR/vault-match.json")
    az network vnet list -o json > "$RUN_DIR/vnets.json" || fail 'No se pudieron listar las VNets.'
    jq --arg n "$TEST_NETWORK_NAME" --arg g "$TEST_NETWORK_RG" --arg l "$NETWORK_LOCATION" '[.[] | select((.name|ascii_downcase)==($n|ascii_downcase)) | select($g=="" or (.resourceGroup|ascii_downcase)==($g|ascii_downcase)) | select($l=="" or (.location|ascii_downcase)==($l|ascii_downcase))]' "$RUN_DIR/vnets.json" > "$RUN_DIR/network-match.json"
    [[ $(jq length "$RUN_DIR/network-match.json") == 1 ]] || fail 'VNet inexistente o ambigua. Revisa region y testNetworkResourceGroup.'
    NETWORK_ID=$(jq -r '.[0].id' "$RUN_DIR/network-match.json")
    echo "Suscripcion: $SUBSCRIPTION_ID | Vault: $VAULT_NAME"
    echo "VNet destino: $NETWORK_ID | Simulacion: $DRY_RUN"
    echo 'AVISO: se conservan subredes e IP de prueba. Este script NO valida aislamiento de red.'
    collection "$ARM$VAULT_ID/replicationProtectedItems?api-version=$API" "$RUN_DIR/inventory.json" || fail 'No se pudo construir el inventario ASR. No se realizaron cambios.'
    
    jq --arg names "$VM_NAMES" '
 ($names|split(",")|map(gsub("^\\s+|\\s+$";"")|ascii_downcase)|map(select(length>0))) as $wanted |
 [.[] | select((.properties.friendlyName // .name | ascii_downcase) as $n | (($wanted|length)==0 or (($wanted|index($n))!=null)))]
    ' "$RUN_DIR/inventory.json" > "$RUN_DIR/selected.json" || fail 'No se pudo filtrar el inventario.'
    COUNT=$(jq length "$RUN_DIR/selected.json")
    [[ "$COUNT" -gt 0 ]] || fail 'No hay instancias seleccionadas.'
    MISSING=$(jq -r --arg names "$VM_NAMES" '([.[]|(.properties.friendlyName // .name)|ascii_downcase]) as $found | $names|split(",")[]|gsub("^\\s+|\\s+$";"")|select(length>0)|. as $n|select(($found|index($n|ascii_downcase))==null)' "$RUN_DIR/selected.json")
    [[ -z "$MISSING" ]] || fail "Instancias no encontradas: $MISSING"
    echo "Instancias seleccionadas: $COUNT (sin filtro: todas las del Vault, no solo westus)."
    jq -r '.[] | [.properties.friendlyName // .name,.properties.providerSpecificDetails.instanceType] | @tsv' "$RUN_DIR/selected.json"
    if [[ "$DRY_RUN" == false ]]; then
        [[ -t 0 ]] || fail 'La ejecucion real requiere terminal interactiva.'
        read -r -p "Escribe APLICAR para procesar $COUNT instancias: " confirm || fail 'No se pudo leer la confirmacion.'
        [[ "$confirm" == APLICAR ]] || fail 'Cancelado. No se realizaron cambios.'
    fi
    
    network_of() {
        jq -r '.properties.providerSpecificDetails | if .instanceType=="InMageRcm" then .testNetworkId // "" else .selectedTfoAzureNetworkId // "" end' "$1"
    }
    production_of() {
        jq -c '.properties.providerSpecificDetails | {selectedRecoveryAzureNetworkId,targetNetworkId,vmNics,nicDetailsList}' "$1"
    }
    record() {
        jq -nc --arg vm "$name" --arg old "$old" --arg new "$1" --arg status "$2" --arg detail "$3" --arg id "$id" --arg proposed "$NETWORK_ID" '{instance:$vm,oldTestNetworkId:$old,newTestNetworkId:$new,proposedTestNetworkId:$proposed,status:$status,detail:$detail,id:$id}' >> "$RUN_DIR/summary.jsonl"
    }
    : > "$RUN_DIR/summary.jsonl"
    # Los elementos tambien se transportan mediante archivos, no argumentos gigantes.
    jq -r '.[].id' "$RUN_DIR/selected.json" > "$RUN_DIR/selected-ids.txt"
    
    index=0
    
    # El controlador del lote recoge el resultado de cada subshell.
    set +e
    
    while IFS= read -r -u 3 id; do
        index=$((index+1))
        old=''
        new=''
        name=${id##*/}
        prefix="$RUN_DIR/item-$(printf '%03d' "$index")"
        url="$ARM$id?api-version=$API"
        
        (
            set -euo pipefail
            
            trap 'rc=$?; printf "ERROR inesperado: instancia=%s, linea=%s, codigo=%s\n" \
            "$name" "$LINENO" "$rc" >&2; exit "$rc"' ERR
            
            if ! az rest --method get --url "$url" -o json > "$prefix.before.json" 2>> "$prefix.error.log"; then
                record '' ERROR_LECTURA 'No se pudo leer configuracion actual.'; exit 0
            fi
            name=$(jq -r '.properties.friendlyName // .name' "$prefix.before.json")
            old=$(network_of "$prefix.before.json")
            provider=$(jq -r '.properties.providerSpecificDetails.instanceType' "$prefix.before.json")
            case "$provider" in
                A2A|InMageAzureV2)
                    jq -n --arg p "$provider" --arg net "$NETWORK_ID" '{properties:{providerSpecificDetails:{instanceType:$p},selectedTfoAzureNetworkId:$net}}' > "$prefix.patch.json"
                jq -n --arg p "$provider" --arg net "$old" '{properties:{providerSpecificDetails:{instanceType:$p},selectedTfoAzureNetworkId:(if $net=="" then null else $net end)}}' > "$prefix.rollback.json" ;;
                InMageRcm)
                    jq -n --arg net "$NETWORK_ID" '{properties:{providerSpecificDetails:{instanceType:"InMageRcm",testNetworkId:$net}}}' > "$prefix.patch.json"
                jq -n --arg net "$old" '{properties:{providerSpecificDetails:{instanceType:"InMageRcm",testNetworkId:(if $net=="" then null else $net end)}}}' > "$prefix.rollback.json" ;;
                *) record "$old" OMITIDO "Proveedor no soportado: $provider"; exit 0 ;;
            esac
            scenario=$(jq -r '.properties.currentScenario.scenarioName // "None"' "$prefix.before.json")
            tfo=$(jq -r '.properties.testFailoverState // "None"' "$prefix.before.json")
            if [[ "$scenario" != None && -n "$scenario" ]] || [[ "$tfo" != None && -n "$tfo" ]]; then
                record "$old" OMITIDO \
                "Estado requiere revision: scenario=$scenario / testFailoverState=$tfo"; exit 0
            fi
            if [[ "${old,,}" == "${NETWORK_ID,,}" ]]; then record "$old" SIN_CAMBIO 'Ya configurada.'; exit 0; fi
            if [[ "$DRY_RUN" == true ]]; then record "$old" SIMULACION 'Sin modificaciones. Ver proposedTestNetworkId en CSV/JSON.'; exit 0; fi
            echo "[$index/$COUNT] $name: actualizando VNet de prueba..."
            if ! az rest --method patch --url "$url" --body "@$prefix.patch.json" -o json > "$prefix.response.json" 2>> "$prefix.error.log"; then
                if az rest --method get --url "$url" -o json > "$prefix.after.json" 2>> "$prefix.error.log"; then
                    new=$(network_of "$prefix.after.json"); record "$new" ERROR_PATCH 'Revisar estado y job antes de reintentar.'
            else record '' ERROR_PATCH 'Estado final desconocido; revisar portal.'; fi
                exit 0
            fi
            deadline=$((SECONDS + TIMEOUT_MINUTES*60)); stable=0
            status=TIMEOUT; detail='No se confirmo en plazo; revisar jobs ASR antes de reintentar.'
            valid_after=false
            while (( SECONDS < deadline )); do
                if az rest --method get --url "$url" -o json > "$prefix.poll.json" 2>> "$prefix.error.log"; then
                    if jq -e '.properties.providerSpecificDetails | type=="object"' "$prefix.poll.json" >/dev/null; then
                        mv "$prefix.poll.json" "$prefix.after.json"; valid_after=true
                        new=$(network_of "$prefix.after.json")
                        scenario=$(jq -r '.properties.currentScenario.scenarioName // "None"' "$prefix.after.json")
                        if [[ "${new,,}" == "${NETWORK_ID,,}" && "$scenario" == None ]]; then
                            stable=$((stable+1))
                            if ((stable >= 2)); then status=VERIFICADO; detail='VNet persistida; consultar jobs y salud ASR por separado.'; break; fi
                    else stable=0; fi
                else stable=0; fi
            else stable=0; fi
                echo "[$index/$COUNT] $name: esperando verificacion; escenario=${scenario:-desconocido}, lecturas estables=$stable."
                sleep "$POLL_SECONDS"
            done
            if [[ "$valid_after" == true ]]; then
                if [[ "$(production_of "$prefix.before.json")" != "$(production_of "$prefix.after.json")" ]]; then
                    status=REVISAR; detail='Las NIC o campos productivos cambiaron; comparar evidencias. Sin reversion automatica.'
                fi
            fi
            record "$new" "$status" "$detail"
            
        ) 2>> "$prefix.error.log"
        
        instance_rc=$?
        
        if (( instance_rc != 0 )); then
            echo "[$index/$COUNT] ERROR inesperado en $name. Se continúa con la siguiente."
            
            # Recuperar los datos disponibles sin asumir que el PATCH no ocurrió.
            if [[ -s "$prefix.before.json" ]]; then
                name=$(jq -r '.properties.friendlyName // .name' \
                "$prefix.before.json" 2>/dev/null) || name=${id##*/}
                
                old=$(network_of "$prefix.before.json" 2>/dev/null) || old=''
            fi
            
            new=''
            
            if [[ -s "$prefix.after.json" ]]; then
                new=$(network_of "$prefix.after.json" 2>/dev/null) || new=''
            fi
            
            record "$new" ERROR_INESPERADO \
            "Codigo $instance_rc. Revisar $prefix.error.log y el estado en Azure antes de reintentar." \
            || {
                echo "ERROR: no se pudo registrar el resultado. Se detiene el lote para no perder trazabilidad." >&2
                exit 1
            }
        fi
        
    done 3< "$RUN_DIR/selected-ids.txt"
    
    set -e
    
    jq -s '.' "$RUN_DIR/summary.jsonl" > "$RUN_DIR/summary.json"
    jq -r '(["Instancia","Antigua Test Network ID","Nueva Test Network ID","Red propuesta ID","Estado","Detalle"]|@csv),(.[]|[.instance,.oldTestNetworkId,.newTestNetworkId,.proposedTestNetworkId,.status,.detail]|@csv)' "$RUN_DIR/summary.json" > "$RUN_DIR/summary.csv"
    echo; echo 'RESUMEN: en simulacion, la red nueva es la real sin modificar; propuesta en columna separada.'
    jq -r '
  def network_name:
    if . == "" then
      "Sin configurar/desconocida"
    else
      split("/")[-1]
    end;

  (
    [
      "Instancia",
      "Antigua Test Network",
      "Nueva Test Network",
      "Red propuesta",
      "Estado"
    ] | @tsv
  ),
  (
    .[] |
    [
      .instance,
      (.oldTestNetworkId | network_name),
      (.newTestNetworkId | network_name),
      (.proposedTestNetworkId | network_name),
      .status
    ] | @tsv
  )
    ' "$RUN_DIR/summary.json" > "$RUN_DIR/summary.tsv"
    if command -v column >/dev/null; then column -t -s $'\t' "$RUN_DIR/summary.tsv"; else cat "$RUN_DIR/summary.tsv"; fi
    echo "Evidencias y resumen CSV: $RUN_DIR"
    echo 'VERIFICADO confirma configuracion leida, no exito de jobs, salud de replicacion ni resultado de un Test Failover.'
    echo 'Las plantillas rollback requieren revision; null para red antes no configurada debe validarse con el proveedor.'
    if jq -e 'any(.[]; .status != "VERIFICADO" and .status != "SIN_CAMBIO" and .status != "SIMULACION")' "$RUN_DIR/summary.json" >/dev/null; then exit 2; fi
)