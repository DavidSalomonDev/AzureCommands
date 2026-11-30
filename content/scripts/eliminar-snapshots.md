---
title: Eliminar snapshots por palabra clave
description: Busca los snapshots de disco cuyo nombre contiene una palabra clave y los elimina, en toda la suscripción o en un grupo de recursos.
category: Respaldo y snapshots
tags: [snapshot, disco, limpieza, eliminar]
operation: delete
language: bash
usage: "bash eliminar-snapshots.sh"
requirements:
  - Azure CLI (`az`) con sesión iniciada (`az login`)
  - Permisos de *Contributor* sobre los snapshots y el grupo de recursos
parameters:
  - name: subscriptionId
    label: Suscripción
    description: ID o nombre de la suscripción donde se ejecuta el script.
    type: string
    required: true
    placeholder: 00000000-0000-0000-0000-000000000000
  - name: palabraClave
    label: Palabra clave
    description: Texto que debe contener el nombre del snapshot (sin distinguir mayúsculas).
    type: string
    required: true
    placeholder: snapdm
  - name: resourceGroup
    label: Grupo de recursos
    description: Opcional. Si se deja vacío, busca en toda la suscripción.
    type: string
    required: false
  - name: dryRun
    label: Solo listar
    description: Con `true` muestra los snapshots encontrados sin eliminarlos.
    type: enum
    required: false
    default: "true"
    options: ["true", "false"]
---

Lista con `az snapshot list` los snapshots cuyo nombre contiene la palabra clave y los elimina
uno por uno con `az snapshot delete --ids`. Muestra en la shell los parámetros usados, una
tabla con lo encontrado, el resultado de cada eliminación y un resumen (eliminados / errores).

**Importante:** la eliminación es irreversible y la coincidencia es por *contiene*, no por
prefijo. Ejecuta primero con `DRY_RUN="true"` y revisa la tabla. No uses el script sobre
snapshots de Azure Backup (grupos `AzureBackupRG_*`).
