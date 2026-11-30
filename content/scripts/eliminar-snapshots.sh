#!/usr/bin/env bash
# Elimina snapshots de disco cuyo nombre contiene una palabra clave (Azure CLI).
set -uo pipefail

# ---------------------------------------------------------------------------
# PARÁMETROS
# ---------------------------------------------------------------------------
SUBSCRIPTION_ID="<subscriptionId>"  # ID o nombre de la suscripción de trabajo
PALABRA_CLAVE="<palabraClave>"      # Texto que debe contener el nombre (ej. snapdm)
RESOURCE_GROUP=""                   # OPCIONAL: vacío = toda la suscripción
DRY_RUN="false"                     # "true" = solo lista, no elimina

# ---------------------------------------------------------------------------
# SUSCRIPCIÓN DE TRABAJO
# ---------------------------------------------------------------------------
az account set --subscription "$SUBSCRIPTION_ID" || {
  echo "No se pudo seleccionar la suscripción '${SUBSCRIPTION_ID}'."
  exit 1
}

# ---------------------------------------------------------------------------
# 1. BUSCAR SNAPSHOTS (sin distinguir mayúsculas/minúsculas)
# ---------------------------------------------------------------------------
RG_ARG=()
[ -n "$RESOURCE_GROUP" ] && RG_ARG=(--resource-group "$RESOURCE_GROUP")

KEY=$(echo "$PALABRA_CLAVE" | tr '[:upper:]' '[:lower:]')
QUERY="[?contains(to_string(to_lower(name)), '${KEY}')]"

echo "--------------------------------------------------"
echo "Suscripción : $SUBSCRIPTION_ID"
echo "Palabra     : $PALABRA_CLAVE"
echo "Resource grp: ${RESOURCE_GROUP:-<todos>}"
echo "--------------------------------------------------"

mapfile -t IDS < <(az snapshot list "${RG_ARG[@]}" --query "${QUERY}.id" -o tsv | tr -d '\r')

if [ "${#IDS[@]}" -eq 0 ] || [ -z "${IDS[0]}" ]; then
  echo "No se encontraron snapshots que contengan '${PALABRA_CLAVE}'."
  exit 0
fi

echo "Snapshots encontrados: ${#IDS[@]}"
az snapshot list "${RG_ARG[@]}" \
  --query "${QUERY}.{Nombre:name,RG:resourceGroup,Creado:timeCreated,GB:diskSizeGb}" \
  -o table

if [ "$DRY_RUN" = "true" ]; then
  echo "[DRY_RUN] No se eliminó nada."
  exit 0
fi

# ---------------------------------------------------------------------------
# 2. ELIMINAR
# ---------------------------------------------------------------------------
OK=0; FAIL=0
for ID in "${IDS[@]}"; do
  [ -z "$ID" ] && continue
  echo "Eliminando: ${ID##*/}"
  if az snapshot delete --ids "$ID" --output none; then
    echo "  [OK] Eliminado"; OK=$((OK+1))
  else
    echo "  [ERROR] No se pudo eliminar"; FAIL=$((FAIL+1))
  fi
done

echo "--------------------------------------------------"
echo "Proceso finalizado. Eliminados: $OK | Errores: $FAIL"
