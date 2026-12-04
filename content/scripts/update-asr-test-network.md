---
title: Cambio masivo de VNet de Test Failover en Azure Site Recovery
description: Actualiza la VNet de prueba de las instancias replicadas de un Vault con simulación, evidencias y resumen CSV.
category: Recuperación ante desastres
tags: [azure, site-recovery, asr, test-failover, networking]
operation: update
language: bash
usage: "bash update-asr-test-network.sh"
requirements:
  - Azure Cloud Shell en Bash con Azure CLI autenticada y jq disponibles.
  - Permisos de lectura sobre Vault y VNet y de actualización de elementos replicados ASR.
  - VNet existente en la misma suscripción seleccionada.
  - Terminal interactiva para confirmar la ejecución real.
parameters:
  - name: subscriptionId
    label: "Suscripción"
    description: "ID o nombre. Vacío utiliza la suscripción activa de Cloud Shell."
    type: string
    required: false
    default: ""
  - name: vaultName
    label: "Recovery Services Vault"
    description: "Vault que contiene las instancias replicadas."
    type: string
    required: true
    default: "ms-eastus-adm-rsv-asr-01"
  - name: vaultResourceGroup
    label: "Grupo de recursos del Vault"
    description: "Vacío: detección automática; se detiene si el nombre es ambiguo."
    type: string
    required: false
    default: ""
  - name: vmNames
    label: "Instancias a modificar"
    description: "Nombres exactos separados por coma, sin distinguir mayúsculas. Vacío: todas las instancias replicadas del Vault."
    type: string
    required: false
    default: ""
  - name: testNetworkName
    label: "Test Failover Network"
    description: "Nombre de la VNet de prueba existente en la suscripción seleccionada."
    type: string
    required: true
    default: "ms-westus-spoke-testfailover-vnet"
  - name: testNetworkResourceGroup
    label: "Grupo de recursos de la VNet"
    description: "Vacío: detección automática."
    type: string
    required: false
    default: ""
  - name: networkLocation
    label: "Región de la VNet"
    description: "Valida la ubicación de la VNet; NO filtra las instancias del Vault."
    type: string
    required: false
    default: "westus"
  - name: dryRun
    label: "Solo simulación"
    description: "true: inventario y vista previa sin PATCH. false: solicita APLICAR en terminal antes del cambio."
    type: enum
    required: true
    default: "true"
    options: ["true", "false"]
  - name: pollSeconds
    label: "Intervalo de verificación (segundos)"
    description: "Tiempo entre lecturas de comprobación."
    type: number
    required: true
    default: "60"
  - name: timeoutMinutes
    label: "Tiempo máximo por instancia (minutos)"
    description: "Timeout de verificación; no cancela operaciones ya aceptadas por Azure."
    type: number
    required: true
    default: "15"
---

## Objetivo y alcance

Cambia únicamente la VNet configurada como Test Failover Network. No ejecuta un
Test Failover, no inicia una conmutación productiva y no envía cambios de subred,
IP, NIC ni VNet de failover productivo.

Con los valores predeterminados selecciona todas las instancias replicadas de
`ms-eastus-adm-rsv-asr-01` y propone `ms-westus-spoke-testfailover-vnet` en `westus`.
La ubicación del Vault se descubre por su recurso, no por el texto de su nombre.
`westus` valida la VNet destino; no limita el inventario a VMs de esa región.
No se fija un número esperado de 24: revise el conteo antes de aplicar.

## Formato para el programa

Este par reproduce el esquema de los archivos backup-vms: Markdown con front matter
YAML, parámetros camelCase y script Bash con marcadores `<parametro>`.
El programa debe reemplazar los marcadores por los valores del formulario.
Un marcador sin reemplazar usa el valor predeterminado interno, por lo que también
se puede ejecutar directamente el archivo para una primera simulación.
Los valores insertados deben ser datos literales confiables, nunca comandos de shell;
el motor del programa debe escapar los valores al generar Bash. No introduzca comillas,
backticks, saltos de línea ni expansiones de shell en el formulario.

## Procedimiento

1. Seleccione la suscripción adecuada en Cloud Shell, o indique `subscriptionId`.
2. Ejecute con `dryRun=true`. Se resuelven Vault y VNet, se inventarían instancias,
   se detecta el proveedor y se guardan evidencias sin enviar actualizaciones.
3. Revise las instancias, sus proveedores, las NIC y las subredes de prueba actuales.
4. Genere la versión con `dryRun=false` y ejecútela en Bash interactivo.
5. Revise el alcance impreso y escriba `APLICAR` para autorizar el lote.
6. Revise el cuadro final y el CSV. Compruebe los jobs y la salud de replicación en ASR.

La aplicación es secuencial. No existe una transacción global ni reversión automática.
Un fallo en una instancia no impide continuar con las demás; un error de descubrimiento
detiene el script antes de cualquier PATCH. Las instancias con operaciones/pruebas
activas o proveedores no soportados se omiten explícitamente.

## Compatibilidad y API

Se utiliza `az rest` con API `2025-08-01`; no requiere instalar la extensión site-recovery.

- A2A e InMageAzureV2: PATCH de `properties.selectedTfoAzureNetworkId`.
- InMageRcm: PATCH de `properties.providerSpecificDetails.testNetworkId`.
- Otros proveedores: OMITIDO, sin intentar convertirlos a otro esquema.

El proveedor se obtiene del elemento replicado. No se presupone que todas las
instancias sean Azure a Azure. La aceptación del PATCH y la configuración efectiva
se deben validar en el entorno: estos archivos no fueron ejecutados contra su tenant.

## Subred 192.168.57.0/24 y aislamiento

Este script NO selecciona la subred `192.168.57.0/24`; el dato facilitado en esta
solicitud es el nombre de la VNet. Conservar las subredes/IP existentes puede dejar
valores incompatibles con la nueva VNet. Valide o ajuste la subred de prueba de cada
NIC antes del simulacro. No interprete VERIFICADO como que las VMs arrancarán en ese
segmento ni como validación funcional del RFC completo.

No comprueba peerings, UDR, VPN, firewalls, NSG ni acceso a producción. Una VNet con
nombre de pruebas no garantiza aislamiento. Si existen dependencias de AD/DNS,
considérelas en un plan de prueba separado.

## Resultados y evidencias

Cada ejecución crea un directorio local único y restringido en el directorio de trabajo:

- Inventario de Vaults y VNets, inventario ASR y selección del lote.
- Por instancia: lectura anterior, PATCH mínimo, plantilla de reversión,
  respuesta de actualización, errores y lectura posterior cuando corresponda.
- Resumen en JSON, TSV y CSV con nombre, IDs completos de red anterior/nueva,
  estado y detalle. La tabla de consola muestra nombres cortos de VNet.

En simulación, la columna nueva contiene la configuración real sin modificar; el
ID propuesto aparece en Detalle del CSV. No se presenta la propuesta como aplicada.

Estados:

- SIMULACION: no se envió ningún cambio.
- SIN_CAMBIO: ya tiene la VNet solicitada.
- VERIFICADO: dos lecturas consecutivas muestran la VNet destino y ningún escenario
  activo. Es verificación de configuración, NO certificado de éxito del job,
  de salud de replicación ni de aislamiento o funcionalidad.
- OMITIDO: proveedor no soportado u operación/prueba activa.
- ERROR_LECTURA / ERROR_PATCH: revisar evidencias y estado actual antes de reintentar.
- TIMEOUT: no se obtuvo la verificación en el plazo; Azure podría seguir trabajando.
- REVISAR: cambiaron las NIC o campos productivos observados durante la ventana;
  comparar antes/después, incluso si hubo cambios concurrentes de otro operador.

Salida 0: lote verificado, sin cambios o simulado; 1: error global/cancelación;
2: al menos un resultado requiere revisión. Una interrupción conserva evidencias,
pero puede dejar el resumen incompleto. Proteja los JSON: contienen metadatos de infraestructura.

## Reversión

Cada plantilla `item-NNN.rollback.json` corresponde al `id` de esa fila del resumen.
Revise el JSON anterior y la plantilla antes de aplicar manualmente un PATCH al mismo
recurso y versión de API. Solo incluye el campo de VNet de prueba y el discriminador
del proveedor. No reenvíe el objeto GET completo como cuerpo de actualización.

Si antes no había red configurada, la plantilla utiliza null: la eliminación del valor
puede variar según proveedor/servicio y debe validarse antes de ejecutar la reversión.
No se garantiza reversión automática hacia un estado no configurado. No se incluyen
comandos de reversión masiva para evitar ejecutarlos por accidente.

## Documentación oficial

- API de actualización: <https://learn.microsoft.com/en-us/rest/api/site-recovery/replication-protected-items/update?view=rest-site-recovery-2025-08-01>
- Prueba de recuperación y red aislada: <https://learn.microsoft.com/en-us/azure/site-recovery/site-recovery-test-failover-to-azure>

## Validación realizada

Se validó la sintaxis Bash con `bash -n` y la coherencia de los parámetros entre ambos
archivos. No se ejecutó el script en Azure ni se realizaron cambios en su suscripción.
