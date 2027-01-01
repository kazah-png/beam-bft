# BEAM-BFT — Informe Técnico (español)

Estado: **v0.1.3** · Repositorio: `github.com/kazah-png/beam-bft` ·
Comunidad objetivo: equipos de sistemas distribuidos e I+D en Elixir/Erlang.

Motores: **Erlang/OTP 29 · Elixir 1.20.5**, **cero dependencias externas** de
consenso o bases de datos (todo sobre `:crypto`, `:rand`, `GenServer`,
`DynamicSupervisor`, `Registry`, `:gen_tcp`).

---

## 1. Resumen

`BEAM-BFT` es un motor **autocontenido** de replicación de máquina de estados a
prueba de fallos bizantinos (BFT) y una tienda de CRDT por estado delta, escrito
desde cero en Elixir/OTP. Combina:

1. Consenso BFT tipo **Tendermint / PBFT** en tres fases, tolerante hasta
   `f` nodos bizantinos con `N = 3f + 1`.
2. **CRDTs** de estado delta (join-semilattice) para lecturas de borde sin
   conflicto.
3. Un **simulador de caos determinista** (particiones asimétricas, pérdidas,
   reordenamiento, equivocación bizantina).
4. Un **verificador de linearizabilidad** automático (Wing & Gong / Knossos).
5. **Durabilidad** mediante write-ahead log con checksum CRC32 y recuperación
   ante crash.
6. Un **transporte TCP real** para despliegue en red.

Todas las garantías de seguridad y convergencia se verifican con una suite
ExUnit determinista de **35 pruebas** (todas verdes).

---

## 2. Arquitectura

```
lib/beam_bft.ex                      API pública + demo (mix beam_bft.demo)
lib/beam_bft/application.ex          Árbol OTP (DynamicSupervisor, Registry)
lib/beam_bft/crypto/auth.ex          Ed25519 (:crypto), SHA-256, raíces Merkle
lib/beam_bft/consensus/
  block.ex                           Block, Transaction, Proposal, Prevote, Precommit...
  quorum.ex                          Certificados 2f+1 y detección de equivocación
  wal.ex                             Write-ahead log con CRC32
  validator.ex                       Máquina de estados BFT pura (reglas de bloqueo)
  validator_server.ex                Host OTP GenServer de un validador
  engine.ex                          Conducción determinista (eventos discretos)
  cluster.ex                         Coordinador de clúster OTP (con wal_dir)
lib/beam_bft/state/
  kv_machine.ex                      KV + CAS replicado y determinista
  delta_crdt.ex                      AWORSet, PN-Counter, LWW, MV (DotContext causal)
lib/beam_bft/network/
  transport.ex                       Comportamiento Transporte
  chaos_router.ex                    Simulador de caos sembrable
  tcp_transport.ex                   Transporte TCP real (tramas con longitud)
lib/beam_bft/verifier/linearizability.ex  Verificador Wing & Gong / Knossos
test/                                35 pruebas ExUnit deterministas
docs/                                 CONSENSUS_SAFETY.md, CHAOS_TESTING.md, éste
```

**Dos motores comparten una sola verdad:**

- La máquina de estados `Validator` es **función pura** (estado inmutable). Se
  ejecuta (a) dentro de procesos `GenServer` en el clúster OTP y (b) en el
  simulador determinista `Engine + ChaosRouter`. Así, la misma lógica es
  reproducible *bit a bit* bajo caos y, a la vez, desplegable en OTP real.

---

## 3. Garantía de seguridad — intersección de quorums

Sea `N = 3f + 1`. Toda votación decisiva exige un quórum de

```
q(N) = ⟦ 2N/3 ⟧ + 1 = 2f + 1
```

**Teorema (intersección).** Dos quórum válidos `Q₁, Q₂ ⊆ V`, con
`|Q₁| = |Q₂| = 2f + 1` sobre `|V| = 3f + 1`, se intersecan en al menos `f + 1`
validadores:

```
|Q₁ ∩ Q₂| ≥ |Q₁| + |Q₂| − N
           = (2f + 1) + (2f + 1) − (3f + 1)
           = f + 1 ≥ 1
```

Como un quórum de `2f + 1` tiene a lo sumo `f` miembros bizantinos, la
intersección contiene al menos `f + 1 ≥ 1` **validadores honestos**.

**Corolario (una sola cadena).** Un validador honesto firma a lo sumo un
mensaje por `(altura, ronda)`, y su firma es criptográficamente infalsificable.
Por tanto dos bloques distintos no pueden reunir `2f + 1` precompromisos en la
misma altura: **a lo sumo un bloque se compromete por altura** ⇒ no hay
bifurcación (split-brain) entre validadores honestos.

Las reglas de bloqueo (`lockedValue` / `validValue`) de `Validator` extienden
esta propiedad entre rondas de la misma altura. Véase `docs/CONSENSUS_SAFETY.md`.

---

## 4. CRDTs de estado delta (join-semilattice)

`join/2` es un join-semilattice: conmutativo, asociativo e idempotente. La suite
lo comprueba sobre **500 historias causales aleatorizadas** por CRDT.

| CRDT | Descripción | Regla de resolución |
|---|---|---|
| `AWORSet` | Observed-Remove add-wins | Un add no observado gana al remove o clear concurrente; los dots observados se conservan |
| `PNCounter` | Contador positivo-negativo | `Σ p − Σ n`; merge por máximo por réplica |
| `LWWRegister` | Última escritura gana | Mayor timestamp lógico; desempate determinista por identificador de réplica |
| `MVRegister` | Multi-valor | Sustituye o vacía las escrituras observadas; conserva las concurrentes no observadas |
| `ORMap` | Mapa observado-remove, add-wins | Elimina los dots observados por clave; resuelve por LWW solo entre escrituras vivas |

`AWORSet.clear/1` elimina todas las incorporaciones observadas sin
reiniciar el contexto causal. Los snapshots atrasados no reviven dots
eliminados; las incorporaciones concurrentes no observadas sobreviven,
incluso para un elemento con el mismo valor. Eliminar un elemento nunca
observado no crea una marca vacía. Se conserva la representación del
estado y no se compacta el historial. Cuatro regresiones verifican
30.000 pasos de 500 historias válidas de tres escritores contra un
registro plano independiente, además de reinserción, identidad exacta
de términos y marcas vacías heredadas.

La `DotContext` (vector de versiones + nube de dots) da el orden causal y hace
que el merge converja al mínimo común superior independientemente del orden.

En `GCounter` y `PNCounter`, `increment/3` acepta una cantidad entera no
negativa; `PNCounter.decrement/3` registra una cantidad en el contador
negativo. Las variantes `/2` conservan la operación unitaria. Cero es un
no-op exacto y los valores negativos o no enteros se rechazan. En el
PN-Counter, cada actualización no nula emite un solo dot, incluso para
cantidades grandes: el contexto cuenta eventos y los buckets acumulan
cantidades. El merge mantiene el máximo por réplica de cada bucket, sin
sumar dos veces una instantánea repetida. Se presupone un escritor único
por identificador estable; no cambia el formato interno.

Cuatro pruebas comprueban las cantidades grandes, invalidaciones, el no-op
de cero y 500 historias válidas de tres escritores (30.000 pasos), con
identificadores distintos `1` y `1.0`, instantáneas anteriores y un registro
independiente de eventos. Se contrastan valores, buckets, contextos
causales y las tres leyes del join.

En `LWWRegister`, el contador lógico del registro avanza una unidad sobre
el máximo observado antes de cada escritura, siguiendo el reloj de
[Lamport (1978)](https://research.cs.wisc.edu/areas/os/Qual/papers/lamport-clocks.pdf).
El merge toma el máximo de los relojes, une las observaciones y combina
los contextos. La resolución ordena primero por timestamp, luego por los
bytes de la representación externa determinista del identificador de
réplica y finalmente por la secuencia del dot. Esto distingue incluso
identificadores como `1` y `1.0`, y presupone un escritor único por
identificador estable. Una escritura posterior a un estado observado
gana independientemente del nombre del escritor; una escritura concurrente
sin relación causal se resuelve por ese orden lógico, no por tiempo físico.
`LWWMap` y `ORMap` heredan el orden de cada registro por clave. Las
regresiones reproducen la prioridad anterior por nombre de réplica y
contrastan 30.000 pasos de 500 historias válidas de tres escritores con
un modelo independiente; incluyen la llegada de instantáneas antiguas.
El conjunto de observaciones sigue sin compactarse y la representación
interna de registros anterior no tiene migración de formato.

La consulta `LWWRegister.fetch/1` devuelve `{:ok, valor}` si existe
una escritura ganadora, incluido `nil` o `false`, y `:error` si no
se ha escrito. `LWWMap.fetch/2` distingue del mismo modo la presencia
de una clave y su valor, con la identidad exacta de términos de Elixir.
Las interfaces previas `value/1` y `get/2` conservan su resultado:
`nil` por ausencia o cuando el valor resuelto es `nil`. Las cinco
regresiones comprueban empates concurrentes, instantáneas atrasadas y
500 historias válidas de tres escritores (30.000 eventos), contrastadas
con un modelo por clave que conserva únicamente la observación ganadora.
No se modifica el estado ni el orden del join.

En `ORMap`, cada clave conserva un registro LWW y un conjunto de dots
eliminados. La operación `put/4` crea un dot nuevo; `remove/2` registra
todos los que conoce en esa clave (ninguno si no la ha visto). El merge
une los conjuntos de eliminación y los registros correspondientes,
sin borrar sus relojes ni sus contextos. Una escritura concurrente
no observada por la eliminación sigue viva aunque los registros
eliminados tuviesen un reloj lógico mayor. Una reinserción no puede ser
borrada por una marca de eliminación antigua. La lectura filtra los
dots eliminados antes de escoger el valor LWW; la presencia de una clave
no depende de que su valor sea distinto de `nil`. `fetch/2` devuelve
`{:ok, valor}` para una clave viva (también si vale `nil`) y `:error`
si está ausente; `get/2` mantiene su resultado anterior. `clear/1`
aplica la eliminación observada a todas las claves conocidas sin
reiniciar sus registros: sobreviven las escrituras concurrentes no
observadas y no resucitan las eliminadas al recibir copias antiguas.

Las seis regresiones de ORMap incluyen 500 historias válidas de tres
escritores y cuatro claves (30.000 eventos), contrastadas con un registro
de eventos independiente, con borrado completo, claves de identidad
exacta (1 y 1.0), entrega de instantáneas antiguas y comprobación de las
leyes del join. No hay compactación de historial ni
migración del formato interno anterior. El auxiliar legado `EWSet` no
es un CRDT observed-remove: no registra dots y las operaciones locales
no son inflacionarias, por lo que un remove antiguo puede ocultar un add
posterior. Para conjuntos replicados se debe usar `AWORSet` (gana el add
concurrente) o `RWSet` (gana el remove concurrente).

El conjunto causal `RWSet` compone un `MVRegister` independiente por
elemento. Cada add o remove escribe una marca nueva y sustituye las
marcas observadas; las marcas concurrentes no observadas sobreviven
al join. Un elemento está presente si su conjunto de marcas vivas
contiene únicamente add. Eliminar un elemento aun no observado crea
una marca remove, que oculta un add concurrente. Un add posterior que
observe todas las marcas remove pendientes recupera la pertenencia,
sin que instantáneas antiguas puedan resucitar marcas sustituidas.
Los índices de dot se mantienen por elemento y los identificadores
de réplica tienen escritor único; el historial no se compacta.
Cinco regresiones contrastan 500 historias de tres escritores
(30.000 eventos) con un registro plano independiente de marcas y
descartes observados, claves de identidad exacta y leyes del join.
La representación y el comportamiento de los otros conjuntos no cambian.

`RWSet.clear(set, replica)` escribe una nueva marca remove en cada
clave conocida localmente, incluso las ya ausentes cuyo historial
sigue almacenado. Las adiciones concurrentes para esas claves pierden;
las claves completamente desconocidas no se ven afectadas. Una adición
posterior que observe todas las marcas pendientes restaura la pertenencia.
Cada borrado crea un dot por clave conocida; sin historial no crea ninguno.
Cuatro pruebas adicionales incluyen 500 historias válidas de tres
escritores (30.000 eventos), contrastadas con un registro independiente
de marcas y descartes y con las leyes del join. No se modifica la
representación ni el protocolo de consenso.


En `MVRegister`, la ausencia de un dot del conjunto de valores vivos, cuando
ese dot figura en el contexto causal, indica que su escritura se ha sustituido.
El merge conserva las entradas vivas comunes y las entradas que el otro contexto
aún no conoce. Así, recibir una copia antigua no resucita un valor reemplazado.
Los identificadores de réplica pertenecen a escritores únicos. Se comprueba
esta regla con tres réplicas, 500 historias que intercambian copias antiguas y
casos dirigidos de resolución de escrituras concurrentes. La operación
`MVRegister.clear/1` vacía el conjunto vivo manteniendo intacto el contexto;
no asigna un dot ni escribe un valor especial. Conserva las escrituras
concurrentes que aún no se han observado, aunque tengan el mismo contenido,
y evita reutilizar dots tras una escritura posterior. Cinco regresiones
comparan 500 historias de tres escritores (30.000 eventos) con un registro
independiente de escrituras y descartes observados, incluida la identidad
exacta de términos. El modelo conserva la
nube completa de dots; no introduce compactación ni un nuevo protocolo de
sincronización. Referencia: Almeida, Shoker y Baquero,
[Delta State Replicated Data Types](https://arxiv.org/abs/1603.01529).

---

## 5. Determinismo, caos y linearizabilidad

- **Caos reproducibile**: `ChaosRouter` deriva cada decisión de entrega de
  `(seed, from, to, fase)`. Partitions, pérdidas y reordenamiento son funciones
  puras de la semilla. La equivocación bizantina se modela enviando dos bloques
  en conflicto firmados por el mismo proponente.
- **Verificador de linearizabilidad** (Knossos / Wing & Gong): dado un historial
  de operaciones concurrentes (`write`/`read`/`cas`/`increment`), busca por
  backtracking con memoización una ordenación secuencial que:
  1. respete el orden parcial de tiempo real (`end(a) < start(b)` ⇒ `a` antes),
  2. respete el orden FIFO por cliente,
  3. reproduzca con el modelo secuencial (KV) todos los resultados observados.
  Si existe, el historial es **linearizable** ⇒ no hay lecturas obsoletas ni
  actualizaciones perdidas (ausencia de split-brain). Además, el verificador
  **detecta** historias no linearizables (control negativo incluido).

---

## 6. Durabilidad y transporte

- **WAL crash-safe**: cada bloque comprometido se registra antes de avanzar de
  altura, con CRC32 por registro; ante cola rasgada/corrupta se trunca y se
  reconstruye el prefijo válido.
- **Recuperación**: `Validator.recover/2` y `recover_from_wal/1` reconstruyen
  log, KV y `state_root` de forma determinista. El clúster OTP acepta `wal_dir`
  y escribe `node-<i>.wal` por validador, recobrándose al reiniciar.
- **Transporte TCP**: `TCPTransport` serializa envelopes y los envía como tramas
  con longitud (`gen_tcp packet: 4`); `deliver/2`, `broadcast/2`, orden estricto
  y puerto efímero. Es la vía de despliegue en red real (la ruta determinista
  sigue siendo el modelo de referencia).

---

## 7. Cómo ejecutar y verificar

```bash
mix deps.get                     # sin dependencias externas
mix compile --warnings-as-errors
mix format --check-formatted
mix test                         # 35 pruebas deterministas (todas verdes)
mix beam_bft.demo                # demo end-to-end: rondas, equivocación, linearizable
```

### Resumen de verificación

| Foco | Suite | Resultado |
|---|---|---|
| Álgebra CRDT (4 CRDTs × 500 historias) | `crdt_semilattice_test.exs` | verde |
| Consenso BFT `N=4 (f=1)` y `N=7 (f=2)` con equivocación | `bft_consensus_test.exs` | verde |
| Caos + linearizabilidad (20 clientes, partición/pérdida) | `chaos_linearizability_test.exs` | verde |
| WAL crash-safe y recuperación | `wal_test.exs`, `recovery_test.exs` | verde |
| Cripto/quorum (firmas forjadas, certificados cortos) | `crypto_quorum_test.exs` | verde |
| Transporte TCP round-trip / broadcast / orden | `tcp_transport_test.exs` | verde |

---
*Informe generado para documentación del proyecto. Detalles formales en
`docs/CONSENSUS_SAFETY.md` y `docs/CHAOS_TESTING.md`.*
