# ZPH v2 — Especificação do Formato e Arquitetura Multi-Thread (Rev. 3)

> **Objetivo:** compressão no nível de **LZMA / 7z (`xz -6` a `xz -9`)**, velocidade de descompressão no nível de **ZSTD / Oodle Kraken-Leviathan**, **suporte multi-thread completo** (compressão **e** descompressão, inter-frame e intra-frame), **determinismo independente do número de threads**, em **100% `@safe` D** (`-preview=dip1000`).
>
> *Nota Rev. 3:* Marco 1 validou em microbenchmark LDC 1.43 o pivô de rANS-16 (que estacionou em `311–359 MiB/s` por dependência serial de multiplicação e spills) para **4-State Interleaved Forward-LSB tANS com LUT `ctxMap` pré-assada** (`zph_tans.d` + `zph_table.d`), atingindo **`899–1005 MiB/s`** em D `@safe` puro (`2,8×–2,9×` mais rápido) com perda `< 0,2%` em tamanho.

---

## 1. Decisão Arquitetural: Por que Formato Independente (ZPH v2) em vez de ZSTD ou LZMA2/7z?

Avaliou-se se os objetivos poderiam ser alcançados mantendo um formato padrão existente (`zstd` ou `xz`/`7z`). A resposta técnica é **não**: ambos possuem tetos físicos impostos pelo próprio *bitstream*, impossíveis de contornar apenas no encoder/decoder.

| Requisito | ZSTD (RFC 8878) | LZMA2 / XZ / 7z | **ZPH v2 (Independente)** |
|---|---|---|---|
| **Ratio nível `xz -6`/`-9`** | **Impossível:** sem filtros BCJ/Delta (−9% a −18% em binários), literais apenas Huffman Order-0 sem `sub-literals` nem contexto `prev`, sem `len-to-dist` nem `align` nos offsets, ML grosso acima de 35 (+38% em logs no `zstd -19`). | **Sim** (referência). | **Sim:** BCJ/Delta por bloco, `subFirst`/`subAll`, Context Map Order-1, `ofCtx` (`len-to-dist`), `ll==0 → ML`, `align`, 7 repeat offsets, matches de 1B/2B, janela até 256 MiB, optimal parsing 2-arrival. |
| **Decode nível ZSTD (600–1500 MB/s/core)** | **Sim** (referência). | **Impossível:** range coder binário adaptativo bit-a-bit cria dependência serial estrita por bit (~60–180 MB/s em código/binários — 5×–12× mais lento que ZSTD). | **Sim:** **4-State Interleaved Forward-LSB tANS** (sem multiplicação no decode, `probLog` 5..12, LUT compacta ≤ 16 KiB em L1d, `ctxMap` pré-assada na LUT), decodificação **batch** de literais e sequências, `ExtraBits` forward 64-bit sem `bswap`, wildcopy 8/16B. |
| **Multi-thread completo + Reprodutibilidade** | Comp MT apenas quebrando janela em chunks; `zstd -d` padrão é single-thread e sem índice nativo de seek. | Comp MT (Fast-LZMA2) quebra janela/probabilidades entre blocos; Decomp MT gasta 6–10 cores só para empatar 1 core de ZSTD. | **Sim (2 níveis):** Seek Index Footer (`SIDX`) para paralelismo **inter-frame** O(1) + **Sync Groups determinísticos** (`syncPoint`) e **RMF paralelo** para paralelismo **intra-frame** bit-idêntico em 1..128 threads. |

---

## 2. Convenções e Regras Normativas

- **Byte order:** todos os inteiros multi-byte são **little-endian**.
- **`varint`:** LEB128 sem sinal (7 bits por byte, grupos baixos primeiro, bit 7 = 1 em todos os bytes exceto o último), no máximo **10 bytes** e valor ≤ `ulong.max`. Um último byte igual a `0x00` quando o varint tem mais de 1 byte é **inválido** (codificação não-canônica).
- **Determinismo estrito (independente de `--threads`):** para o mesmo `(input, level, chunkSize)`, o arquivo `.zph` produzido é **idêntico byte a byte** em qualquer máquina e com qualquer número de threads (`1`, `4`, `16` ou `128`). Nenhuma decisão depende de ponto flutuante ou de contagem de CPUs.
- **Validação estrita:** todo bit marcado como reservado **deve** ser `0`; qualquer violação de limite, overflow aritmético em somas de tamanhos, `startPadBits >= 8`, bits de padding iniciais não-zero, bits sobrando no stream tANS ou byte extra após o fim de stream deve ser rejeitado com `ErrorKind.corruptInput`.

---

## 3. Estrutura de Frames e Índice Multi-Thread (`SIDX`)

Um fluxo `.zph` é uma concatenação de um ou mais **Data Frames** e/ou **Skippable Frames**. `isZphMagic` reconhece ambos os prefixos (`0x5A 0x50 0x48 0xB1` e `0x5A 0x50 0x48 0xB0`). Um fluxo válido contendo apenas Skippable Frames decodifica para `0` bytes.

### 3.1. Data Frame (v2)

```
magic        4 bytes   0x5A 0x50 0x48 0xB1  ("ZPH\xB1")
version      1 byte    2  (o decoder pode manter suporte legado a version == 1)
flags        1 byte    bit 0: hasChecksum (XXH64 de 8 bytes ao final do frame)
                       bit 1: hasContentSize (contentSize varint presente)
                       bits 2..7: 0 (reservados)
windowLog    1 byte    10 .. 28  (window = 1 << windowLog: 1 KiB .. 256 MiB)
contentSize  varint    [presente somente se flags.bit1 == 1]
blocks       ...       blocos até produzir contentSize bytes (se bit1 == 1),
                       ou até o marcador de fim de frame 0xFF (se bit1 == 0)
checksum     8 bytes   [se flags.bit0 == 1] XXH64 (seed 0) do conteúdo original
                       (após inversão de eventuais filtros de bloco)
```

- Cada frame inicia com janela vazia, **7 repeat offsets iniciais** `zphInitialReps = [1, 4, 8, 16, 32, 64, 128]` e estado de tabelas/mapas limpo.
- `contentSize` opcional (`bit 1 == 0`) permite compressão em streaming puro (`stdin → stdout`) sem conhecer o tamanho total antecipadamente.

### 3.2. Skippable Frame

```
magic        4 bytes   0x5A 0x50 0x48 0xB0  ("ZPH\xB0")
payloadSize  4 bytes   uint32 LE
payload      payloadSize bytes (ignorado por decoders em streaming)
```

### 3.3. Seekable Multi-Frame Index Footer (`SIDX`)

Para arquivos com múltiplos frames (ou acesso aleatório / `zipd info` em O(1)), o encoder grava um **Skippable Frame** ao final do arquivo:

```
magic          4 bytes   0x5A 0x50 0x48 0xB0  (Skippable Frame)
payloadSize    4 bytes   uint32 LE (= tamanho em bytes de tag .. footerMagic)
tag            4 bytes   "SIDX" (0x53 0x49 0x44 0x58)
numFrames      4 bytes   uint32 LE
entries        ...       numFrames pares: (compFrameSize varint, uncompFrameSize varint)
indexChecksum  4 bytes   32 bits baixos de XXH64(tag .. fim de entries)
backOffset     4 bytes   uint32 LE (= 8 + payloadSize; distância do início do SIDX até EOF)
footerMagic    4 bytes   0x5A 0x50 0x48 0xB9  ("ZPH\xB9")
```

**Regras de validação e proteção contra zip-bomb (`SIDX`):**
1. Ao abrir um arquivo regular com seek, o decoder lê os últimos 8 bytes; se `footerMagic == 0x5A 0x50 0x48 0xB9` e `backOffset <= fileSize`, salta para `fileSize - backOffset`, verifica `magic == "ZPH\xB0"`, `tag == "SIDX"` e `indexChecksum`.
2. Calcula os offsets acumulados com **aritmética checada contra overflow de `ulong`** e exige `sum(compFrameSize) == fileSize - backOffset`, além de verificar que cada offset comprimido começa com `0x5A 0x50 0x48 0xB1` (ou `0xB0`). Se falhar (ex.: concatenação `cat a.zph b.zph > c.zph`), descarta o índice silenciosamente e usa varredura de frames.
3. **Anti-DoS:** o decoder **nunca** pré-aloca buffers nem faz `ftruncate` confiando cegamente em `uncompFrameSize` do `SIDX`; a escrita usa janelas limitadas pelo governador `maxMemory` e valida cada frame individualmente.

---

## 4. Blocos, Sync Points e Filtros Reversíveis

### 4.1. Cabeçalho de Bloco

```
blockHeader  1 byte    bits 0..1: type
                                  0 = raw
                                  1 = rle
                                  2 = compressed
                                  3 = end-of-frame (válido APENAS se blockHeader == 0xFF
                                      e flags.hasContentSize == 0)
                       bits 2..4: filter
                                  0 = none
                                  1 = BCJ x86-64
                                  2 = BCJ ARM64
                                  3 = Delta-1
                                  4 = Delta-2
                                  5 = Delta-4
                                  6 = Delta-8
                                  7 = reserved
                       bit  5:    syncPoint
                                  0 = herda reps[7] e tabelas/mapas salvos dos blocos anteriores
                                  1 = reseta reps[7] para [1, 4, 8, 16, 32, 64, 128] E limpa
                                      o histórico de tabelas/mapas `repeat` (mantendo 100% da
                                      janela LZ de histórico!)
                       bits 6..7: 0 (reservados, exceto quando blockHeader == 0xFF)
decodedSize  varint    1 .. 1 MiB (1 << 20)  [ausente se blockHeader == 0xFF]
```

Payload conforme `type`:
- **`raw` (0):** `decodedSize` bytes literais (em espaço LZ).
- **`rle` (1):** 1 byte repetido `decodedSize` vezes (em espaço LZ).
- **`compressed` (2):** `compSize` (`varint`), seguido de `compSize` bytes de bloco comprimido.

> **Papel de `syncPoint` (Paralelismo Intra-Frame Determinístico):** a cada **Sync Group** fixo definido pelo nível (ex.: a cada 4 MiB decodificados), o primeiro bloco liga `syncPoint = 1` (perda < 0,004% de ratio). Como `syncPoint` limpa simultaneamente `reps[7]` e o estado de tabelas `repeat` (preservando toda a janela LZ de até 256 MiB!), tanto os workers do encoder quanto os workers do decoder conseguem processar cada Sync Group **de forma 100% independente em fila dinâmica**, produzindo saída **idêntica para qualquer `--threads`**.
>
> Blocos `raw` e `rle` (com `syncPoint == 0`) preservam inalterados `reps[7]` e todas as tabelas/mapas salvos para `repeat` (como no RFC 8878).

### 4.2. Semântica dos Filtros vs. Janela LZ

- **A janela LZ (`w.buf`) armazena sempre os bytes em espaço LZ (pré-inversão do filtro).**
- Quando um bloco produz `n = decodedSize` bytes em `w.buf[start .. start + n]`:
  - Se `filter == 0` (`none`): envia estritamente `w.buf[start .. start + n]` para `XXH64` e `sink` (**zero-copy**, excluindo qualquer margem de wildcopy).
  - Se `filter != 0`: aplica o filtro inverso de `w.buf[start .. start + n]` para `filterBuf[0 .. n]` (≤ 1 MiB) usando `baseIp = framePos` (posição inicial do bloco no frame), e envia `filterBuf[0 .. n]` para `XXH64` e `sink`. `w.buf` permanece intacto em espaço LZ.

### 4.3. Especificação Exata dos Filtros (100% Bijetivos para Qualquer Entrada)

1. **`BCJ x86-64` (1):** inicializa `cooldown = 0` e varre `i = 0` enquanto `i + 5 <= n`:
   - Se `cooldown == 0 && (b[i] == 0xE8 || b[i] == 0xE9) && (b[i + 4] == 0x00 || b[i + 4] == 0xFF)`:
     - Lê `src = load32LE(b, i + 1)` e extrai `v25 = src & 0x01FF_FFFF`.
     - `ip = cast(uint)((framePos + i + 5) & 0x01FF_FFFF)`.
     - **Encode:** `d25 = (v25 + ip) & 0x01FF_FFFF`.
     - **Decode:** `d25 = (v25 - ip) & 0x01FF_FFFF`.
     - Grava `(d25 & 0x00FF_FFFF) | ((d25 & 0x0100_0000) ? 0xFF00_0000 : 0x0000_0000)` em `i + 1 .. i + 5`.
     - Avança `i += 5` (mantendo `cooldown == 0`, preservando 100% de `CALL`/`JMP` consecutivos).
   - Caso contrário (`b` copiado sem alteração): se `b[i] ∈ {0xE8, 0xE9}` define `cooldown = 3`; senão decrementa `cooldown` se `> 0`; avança `i += 1`.
   - *Propriedade:* o `cooldown` garante que nenhum `CALL`/`JMP` pulado tenha seu byte `i + 4` sobrescrito posteriormente, assegurando bijeção exata módulo $2^{25}$ para **qualquer** sequência de bytes (mesmo padrões adversariais densos em `0xE8/0xE9`), e chamadas dentro de ±16 MiB do alvo convergem para `target mod 2^25` independentemente de `framePos` (mesmo em frames de 256 MiB).

2. **`BCJ ARM64` (2):** para `i = 0, 4, 8, ...` (`i + 4 <= n`):
   - Lê `insn = load32LE(b, i)`.
   - Se `(insn & 0xFC00_0000) == 0x9400_0000` (`BL`):
     - `imm = insn & 0x03FF_FFFF`; `pc = cast(uint)((framePos + i) >> 2)`.
     - **Encode:** `imm = (imm + pc) & 0x03FF_FFFF`; **Decode:** `imm = (imm - pc) & 0x03FF_FFFF`.
     - Grava `0x9400_0000 | imm`.

3. **`Delta-S` (3..6, `S ∈ {1, 2, 4, 8}`):** por bloco independente:
   - **Encode:** `out[i] = cast(ubyte)(src[i] - (i >= S ? src[i - S] : 0))`.
   - **Decode:** `out[i] = cast(ubyte)(src[i] + (i >= S ? out[i - S] : 0))`.

---

## 5. Motor de Entropia Unificado: 4-State Interleaved Forward-LSB tANS

Todo stream comprimido no ZPH v2 usa **tANS estilo FSE** com escritor **Reverse-LSB** (`RevLsbBitWriter`) e leitor sequencial **forward little-endian 64-bit** (`load64LE`, zero `bswap` e zero `rbit`).

### 5.1. Matemática, Precisão (`probLog` 5..12), Garantia de L1d (≤ 16 KiB) e LUT `ctxMap` Pré-Assada

- Precisão de tabela: **`probLog ∈ {5, 6, 7, 8, 9, 10, 11, 12}`** (`M = 1u << probLog`, `32 .. 4096`, `tableMask = M - 1`).
  - Permitir `probLog` até `5` evita inflar cabeçalhos e acelerar construção de tabelas em blocos curtos e alfabetos pequenos (`Align` com 16 símbolos, `LL` com 50 símbolos), mantendo tabelas pequenas no cache L1d.
- **Teto normativo por quantidade de tabelas na família (garante ≤ 16 KiB contíguos no cache L1d):**
  - 1 tabela → `probLog ≤ 12` (`≤ 16 KiB`)
  - 2 tabelas → `probLog ≤ 11` (`≤ 16 KiB`)
  - 4 tabelas → `probLog ≤ 10` (`≤ 16 KiB`)
  - 8 tabelas → `probLog ≤ 9` (`≤ 16 KiB`)
  - 16 tabelas → `probLog ≤ 8` (`≤ 16 KiB`)
- **Layout da LUT de decode (array plano `uint[4096] lut`, 4 bytes/slot, zero multiplicações no hot loop):**
  ```
  bits  0..15: newStateIdx (0 .. 4095)
  bits 16..23: symbol      (0 .. 255)
  bits 24..31: nbBits      (0 .. probLog)
  ```
  - Para sub-tabelas **RLE** dentro de uma família multi-tabela, cada slot `u ∈ [0, M - 1]` é preenchido com `newStateIdx = u`, `symbol = rleSym`, `nbBits = 0` — zero mudança de estado e zero branches no loop.
  - **Otimização `ctxMap` pré-assada (para famílias `BatchO1` de 8 tabelas):** após construir as 8 sub-tabelas, `bakeTansO1CtxMap` grava diretamente o deslocamento da próxima sub-tabela no campo `newStateIdx` de cada slot: `bakedNext = (ctxMap[symbol] << probLog) | (newStateIdx & tableMask)`, e guarda `initCtxOffset = ctxMap[0] << probLog`. Como `nextState + lowBits < M`, nunca há vai-um para os bits de contexto — **suportando qualquer `ctxMap[256]` arbitrário com zero lookup de `ctxMap` e zero registradores extras no loop quente**!
- **Espalhamento de símbolos e passo de decode/encode:**
  - Espalhamento coprimo idêntico nos dois lados: `step = (M >> 1) + (M >> 3) + 3`, `pos = (pos + step) & (M - 1)`.
  - **Decode (forward LSB):**
    ```d
    immutable uint c = dt.lut[s & mask];
    sym = cast(ubyte)(c >> 16);
    immutable uint nb = c >> 24;
    s = (c & 0xFFFFu) + readBitsLE(nb);
    ```
  - **Encode (reverso com `RevLsbBitWriter`):** a partir de `TansSymbolTT(deltaNbBits, deltaFindState)`, emite `(state & ((1u << nbBitsOut) - 1))` de `nbBitsOut = (state + deltaNbBits) >> 16` bits e transiciona `state = stateTable[(state >> nbBitsOut) + deltaFindState]`.

### 5.2. Descrição de Tabelas (`zph_table.d`, 100% Alinhada a Byte nas Fronteiras)

- **Stream Order-0 autônomo:** prefixado por 1 byte `hdrFlag`:
  - `hdrFlag == 0x80`: frame RLE compacto de 2 bytes `[0x80, rleSym]` (zero bitstream extra).
  - `hdrFlag == 0x00`: seguido de descrição compacta de 1 tabela (cabeçalho de 3 bits `probLog - 5`, contagens normalizadas com `≥ 2` símbolos somando `1 << probLog`, padding `0` até o fim do byte), seguida do stream `[startPadBits, bitstream...]`.
- **Família multi-tabela (`nt ∈ {2, 4, 8}`):**
  1. `hdr` (1 byte): `bits 0..2` = `probLog - 5` (respeitando o teto da família); `bits 3..7` = `0`.
  2. `rleMask` (1 byte): bit `t` (`0 .. nt - 1`) = `1` se a sub-tabela `t` é RLE/constante (ou vazia, codificada com símbolo `0`), `0` se possui distribuição tANS; bits `nt .. 7` = `0`.
  3. Símbolos RLE: 1 byte por cada bit `1` em `rleMask`, em ordem crescente de `t` (alinhado a byte).
  4. Sub-tabelas: para cada `t` com bit `0` em `rleMask`, uma descrição normalizada iniciada em fronteira de byte (sem repetir `probLog`, soma exata `== 1 << probLog`).
- **Família de 16 tabelas (`Ctx`):** serializada como dois descritores consecutivos de família de 8 tabelas exigindo o mesmo `probLog` (`≤ 8`).

### 5.3. Empacotamento de Stream (`tansStream`)

Chamado quando `N >= 1` (exceto no caso 1-tabela RLE `[0x80, rleSym]`):
- **Formato físico compartilhado:** 1 byte `startPadBits` (`0 .. 7`), seguido de `stream[1 .. $]` onde os `startPadBits` LSBs do byte `stream[1]` são obrigatoriamente `0`. A leitura avança forward little-endian a partir do bit `startPadBits` (sem bit de sentinela e sem `bswap`), lendo inicialmente `lanes` estados de `probLog` bits (`0 .. M - 1`).
- **Modo 1-state** (usado em `BatchO1` com `N < 64` ou em modos `inline`): `1` estado inicial de `probLog` bits, `N - 1` passos com leitura LSB, emissão final do último símbolo com `0` bits.
- **Modo 4-state paralelo (`Order-0` / `Ctx`, `N >= 1`):** `lanes = min(4, N)` estados iniciais; `N - 4` passos em grupos de 4 interleaved `(lane 0..3)` via janela segura + cauda escalar, seguidos pelos últimos `lanes` símbolos sem leitura de bits.
- **Modo 4-state paralelo (`BatchO1`, `N >= 64`):** divide `N` em 4 quartos contíguos (`q = N / 4`, faixas `[0, q)`, `[q, 2q)`, `[2q, 3q)`, `[3q, N)`, cada quarto iniciando com `prev = 0`), `4` estados iniciais (`initOff | st[l]`), `q - 1` passos interleaved nos 4 quartos, emissão final dos quartos `0..2` e cauda de `1 + (N & 3)` símbolos no quarto 3.
- **Validação final obrigatória:** ao concluir, o decoder **deve** verificar `startPadBits < 8`, bits de padding iniciais iguais a `0` e consumo exato no último byte (`bytePos == stream.length && bitPos == 0`).

---

## 6. Bloco Comprimido

```
nLit              varint    total de literais do bloco (0 .. decodedSize)
nSeq              varint    total de sequências do bloco (0 .. decodedSize)
literalsSection             [ausente se nLit == 0]
sequencesSection            [ausente se nSeq == 0]
```

Invariante obrigatório: `nLit + sum(matchLen) == decodedSize`. Se `nSeq == 0` e `nLit == 0`, inválido (`decodedSize >= 1`).

---

## 7. Seção de Literais

```
litMode   1 byte   bits 0..1: coding    (0 = raw, 1 = rle, 2 = tANS, 3 = repeat)
                   bits 2..3: transform (0 = none, 1 = subAll, 2 = subFirst, 3 = reserved)
                   bits 4..6: context   (0 = order0, 1 = pos4, 2 = batchO1,
                                         3 = inlineO1, 4 = inlineRef, 5..7 = reserved)
                   bit 7:     reuseMap  (se batchO1/inlineO1: 1 = reusa ctxMap salvo;
                                         deve ser 0 nos demais contextos)
```

Regras de validade e persistência de estado:
- Se `coding ∈ {raw, rle}` e `transform != subFirst`: `context` deve ser `0`.
- `coding == repeat` reutiliza as últimas tabelas literais tANS salvas neste frame desde o início do frame ou último `syncPoint == 1` (mesmo que tenha havido blocos `raw`/`rle` intermediários), exigindo o mesmo `context` (e mesmo `kLog` se `batchO1`/`inlineO1`).
- `transform == subFirst` só permite contextos batch (`context ∈ {order0, pos4, batchO1}`).

### 7.1. Context Map (`ctxMap[256]`)

Presente quando `context ∈ {batchO1, inlineO1}` e `reuseMap == 0` (e salvo no estado do frame até o próximo `syncPoint`):
```
mapHdr    1 byte   bits 0..1: kLog (1 → 2 tabelas, 2 → 4 tabelas, 3 → 8 tabelas; 0 inválido)
                   bits 2..3: mapMode
                               0 = mapa pré-definido ASCII/Binary (0 bytes extras)
                               1 = raw empacotado (256 * kLog / 8 = 32, 64 ou 96 bytes)
                               2 = RLE (bytes [runMinus1 : 5b | cluster : 3b] até somar exatos 256)
                               3 = reserved
                   bits 4..7: 0 (reservados)
```

### 7.2. Semântica dos Modos de Transformação e Contexto

1. **`none` (0) e `subAll` (1):**
   - `order0` (0): 1 tabela (se `coding == tANS`) + `streamSize varint` + `tansStream(nLit)` → `litBuf[0..nLit]` (**4-way batch**).
   - `pos4` (1): família de 4 tabelas (`p & 3`), 3 varints `n0, n1, n2` (`n0 + n1 + n2 <= nLit`, `n3 = nLit - n0 - n1 - n2`). Para cada bucket `s = 0..3`:
     - Se `n_s == 0` **ou** a sub-tabela `s` é RLE (`rleMask` bit `s == 1`, inclusive via `repeat`): **nenhum stream é gravado** (o decoder preenche `n_s` cópias do símbolo RLE via `memset`).
     - Caso contrário: `streamSize varint` + `tansStream(n_s)` (**4-way batch** mesmo em buckets desbalanceados).
   - `batchO1` (2): `ctxMap[256]` (se `reuseMap == 0`) + família de `K` tabelas + `streamSize varint` + `tansStream(nLit)`. A LUT de decode já traz `ctxMap` pré-assada (`bakedNext`), portanto o loop 4-way dos 4 quartos executa com o mesmo custo de instrução de Order-0 (sem lookup extra de `ctxMap`).
   - `inlineO1` (3) / `inlineRef` (4): 1-state tANS decodificado durante a execução LZ, usando `ti = ctxMap[out[p - 1]]` ou `ti = ref >> 6`. O encoder só habilita modos inline em single-thread / `--max-ratio` quando superam todos os modos batch acima de `speedBias` (em modo multi-thread intra-frame são desabilitados ou fortemente penalizados para nunca serializar o Estágio B).
   - Em `subAll`, no loop LZ cada literal recebe `buf[o + k] = cast(ubyte)(litBuf[li + k] + buf[o - rep0 + k])` (se `rep0 <= framePos + o + k`, senão `ref = 0`).

2. **`subFirst` (2) — Separação estilo LZMA 100% em Batch:**
   - Partição estritamente autossuficiente no bloco:
     - Literais da sequência `0` (antes do 1º match do bloco) → `contLits`.
     - Sequências `i = 1 .. nSeq - 1` com `litLen > 0`: 1º literal (`k == 0`) → `firstLits` como `(L - ref) & 0xFF`; demais (`k >= 1`) → `contLits` como `L`.
     - Literais finais após a última sequência (se `nSeq > 0` e `remLit > 0`): 1º literal → `firstLits`; demais → `contLits`.
   - O decoder valida `nFirstLit` contra a contagem exata derivada de `llCodes[]` e `nLit`.
   - Layout:
     1. `nFirstLit` (`varint`, `0 .. nLit`)
     2. Sub-seção `firstLits` (ausente se `nFirstLit == 0`): 1 byte `firstCoding` (`0=raw, 1=rle, 2=tANS, 3=repeat`, com slot de reuso próprio), 1 tabela (`probLog ≤ 12` se `tANS`), `streamSize varint` + `tansStream(nFirstLit)` (**4-way batch**).
     3. Sub-seção `contLits` (ausente se `nLit - nFirstLit == 0`): segue `coding` e `context` (`order0`, `pos4` ou `batchO1`) de `litMode` (**4-way batch**).

---

## 8. Seção de Sequências (100% 4-way Batch)

```
seqModes   1 byte   bits 0..1: llMode (0 = new, 1 = RLE, 2 = repeat, 3 = reserved)
                    bits 2..3: mlMode (0 = new, 1 = RLE [mlCtx=0], 2 = repeat, 3 = reserved)
                    bits 4..5: ofMode (0 = new, 1 = RLE [ofCtx=0], 2 = repeat, 3 = reserved)
                    bit 6:     mlCtx  (0 = 1 tabela, 1 = 2 tabelas: llCode == 0 vs llCode > 0)
                    bit 7:     ofCtx  (0 = 1 tabela, 1 = 4 tabelas por bucket(mlCode))
seqFlags   1 byte   bits 0..1: alMode (0 = off/raw, 1 = RLE, 2 = new tANS, 3 = repeat)
                    bits 2..7: 0 (reservados)
```

### 8.1. Ordem dos Streams

1. **Descrições de tabelas** (para famílias com modo `new`, ou 1 byte símbolo se `RLE`; `repeat` reutiliza a última tabela salva da família desde o último `syncPoint`, exigindo o mesmo `mlCtx`/`ofCtx`): `LL` (1), `ML` (1 ou 2), `OF` (1 ou 4), `Align` (0 ou 1).
2. **`LL` stream** (`size varint` + `tansStream(nSeq)`, omitido se `llMode == RLE`) → `llCodes[0..nSeq]` (**4-way batch**).
3. **`ML` stream** (`size varint` + `tansStream(nSeq)`, omitido se `mlMode == RLE`) → `mlCodes[0..nSeq]` (**4-way batch**, consultando `llCodes[i] == 0 ? 0 : 1` quando `mlCtx == 1`).
4. **`OF` stream** (`size varint` + `tansStream(nSeq)`, omitido se `ofMode == RLE`) → `ofCodes[0..nSeq]` (**4-way batch**, consultando `bucket(mlCodes[i])` quando `ofCtx == 1`).
5. **`Align` stream:** `nAlign` é a contagem de `ofCodes[i] >= 17`.
   - Presente **somente se `alMode ∈ {2, 3}` E `nAlign > 0`**: `size varint` + `tansStream(nAlign)` → `alNibbles[0..nAlign]` (**4-way batch**). (Se `nAlign == 0`, nenhum byte de stream é emitido.)
   - Se `alMode == 1` (RLE): usa a constante lida em (1) com 0 bits de stream.
6. **`ExtraBits` stream** (restante do bloco): bitstream **forward LSB-first** com `(llx, mlx, ofxHi)` para `i = 0 .. nSeq - 1`. Bits não usados no último byte devem ser `0` e o stream deve terminar exatamente ao fim do bloco.

### 8.2. Alfabetos e Regra dos 7 Repeat Offsets

- **`LL` (`0..49`), `ML` (`0..119`, `matchLen - 1`), `OF` (`0..62`, `0..6` repeats + `7..62` novos offsets até `2^28`):** conforme tabelas base/extra. `ofCode >= 17` equivale exatamente a `eb >= 4`.
- **Atualização determinística de `reps[7]` (sem deduplicação, idêntico ao RFC 8878 §3.1.1.5):**
  - Se `litLen > 0` e `ofC < 7`: `offset = reps[ofC]`; move `reps[0 .. ofC - 1] → reps[1 .. ofC]` e `reps[0] = offset`.
  - Se `litLen == 0` e `ofC < 6`: `offset = reps[ofC + 1]`; move `reps[0 .. ofC] → reps[1 .. ofC + 1]` e `reps[0] = offset`.
  - Se `litLen == 0` e `ofC == 6`: `offset = reps[0] > 1 ? reps[0] - 1 : 1`; move `reps[0..5] → reps[1..6]` e `reps[0] = offset`.
  - Se `ofC >= 7`: `offset = offBaseTable[ofC] + ofx`; move `reps[0..5] → reps[1..6]` e `reps[0] = offset`.
  - *Nota normativa:* o array `reps[]` **nunca** remove duplicatas ao inserir `reps[0] - 1` ou novo offset; o encoder deduplica apenas ao sondar candidatos no parser, garantindo sincronismo exato.
  - Validação: `1 <= offset <= min(framePos + o, window)` e `o + matchLen <= blockEnd`.

---

## 9. Arquitetura Multi-Thread Completa e Governador de Memória

### 9.1. Compressão Multi-Thread (Determinística em 1..128 Threads)

1. **`chunkSize = 0` ("Auto por Codec" em `settings.d`):**
   - Corrige o comportamento atual onde `chunkSize = 1 MiB` cortava a janela do ZPH por padrão no modo multi-thread. Para ZPH, `auto` usa **`max(64 MiB, 1 << windowLog)`** (até `256 MiB`), ativando paralelismo **intra-frame** em arquivos únicos médios/grandes e **inter-frame + `SIDX`** acima disso!
2. **Intra-Frame (janela sólida de até 256 MiB, 100% bit-idêntico em qualquer `--threads`):**
   - **Etapa 1 — Block Split + Pré-filtros + Checksum em paralelo:** divide em blocos adaptativos (16 KiB–1 MiB), marca `syncPoint = 1` no primeiro bloco de cada **Sync Group fixo de 4 MiB**, detecta/aplica `BCJ`/`Delta` em paralelo gerando `lzInput[0..n]` e calcula `XXH64` do original em paralelo.
   - **Etapa 2 — RMF Paralelo em 2 Estágios (Memória Enxuta):** todos os `T` threads constroem sobre `lzInput` uma **tabela compacta `uint32[n]`** (4 bytes/posição = 128 MiB para janela de 32 MiB, 1 GiB no máximo em 256 MiB), **sem** materializar `ZphMatch[]` do frame inteiro na RAM!
   - **Etapa 3 — Fila Dinâmica de Sync Groups (Zero Stragglers):** workers puxam Sync Groups de 4 MiB de uma fila atômica; para cada bloco do grupo, expandem os matches candidatos localmente (~4 MiB de scratch por worker), rodam o Optimal Parser + tANS e devolvem os blocos prontos.
   - **Etapa 4 — Escrita Ordenada:** grava os blocos na ordem lógica e anexa o `SIDX` se houver múltiplos frames.

### 9.2. Descompressão Multi-Thread + Governador `maxMemory`

1. **Governador de Memória (`maxMemory`, padrão ex.: `min(50% RAM, 4 GiB)`):**
   - Impede explosão de RAM quando um arquivo com `window = 256 MiB` é descomprimido com `-T 16` (16 janelas completas custariam > 6 GiB!). O decoder limita o número de frames simultâneos a `activeFrames = clamp(maxMemory / frameWindowMem, 1, T)` e aloca as threads restantes como **workers intra-frame** (~2 MiB por bloco)!
2. **Inter-Frame via `SIDX`:** despacho O(1) para até `activeFrames` pipelines independentes.
3. **Intra-Frame via Sync Groups e Pipeline:**
   - Graças ao `syncPoint == 1` a cada 4 MiB, os workers do **Estágio A** nem precisam de coordenador serial para tabelas entre Sync Groups: saltam direto para cada Sync Group e decodificam cabeçalhos + todos os streams tANS (`LL`, `ML`, `OF`, `Align`, `firstLits`, `contLits`) 100% em paralelo! (Se algum bloco raro de `--max-ratio` usar `inlineO1`/`inlineRef`, o Estágio A decodifica suas sequências e deixa apenas o stream 1-state literal para o Estágio B.)
   - **Estágio B (LZ Thread):** executa `ExtraBits` + `copyShort`/`subAll` + wildcopy `copyMatch` (2–4 GB/s).
   - **Estágio C (Workers):** aplica filtro inverso (`BCJ`/`Delta`) + `XXH64` por bloco em paralelo antes da escrita ordenada.

---

## 10. Engenharia de Performance em `@safe` D + LDC

### 10.1. Loop Quente tANS 4-Way Forward-LSB *Safe-Chunked* (`@safe` puro)

```d
while (lk + 16 <= qSteps && lBytePos + 136 <= stream.length)
{
    scope const(ubyte)[] w = stream[lBytePos .. lBytePos + 136];
    ubyte[16] out0 = void, out1 = void, out2 = void, out3 = void;
    uint relBit = lBitPos;
    foreach (t; 0 .. 16)
    {
        // `load64LE` (pragma(inline,true) + slice de 8B) e lutMask estático eliminam
        // checagens de fronteira por passo; `ls0..ls3` ficam pinados em GPRs:
        immutable ulong chunk = load64LE(w, (relBit >> 3) & 127) >> (relBit & 7);
        immutable uint c0 = dt.lut[ls0 & lutMask]; // (idêntico p/ Order-0 e BatchO1 pré-assado!)
        // ... shrx + bzhi nas 4 lanes, atualiza ls0..ls3 e grava out0..out3 ...
    }
    d0[lk .. lk + 16] = out0[]; // ... vmovdqu/vmovups coalesced ao fim de 16 passos
    lk += 16; lBytePos += relBit >> 3; lBitPos = relBit & 7;
}
```

- **Benchmark Empírico (Ryzen 7 5700X, LDC 1.43 `-O3 -release -mcpu=native -preview=dip1000`, 16 MiB @safe puro):**
  - rANS-16 escalar (baseline descartada): `352,7 MiB/s` Order-0 / `311,1 MiB/s` BatchO1 (`256 KiB x 64`).
  - **tANS-4 Forward-LSB + LUT pré-assada:** **`1005,2 MiB/s` raw** (`922,7 MiB/s` framed) em Order-0 e **`898,8 MiB/s` raw** (`866,3 MiB/s` em stream 16 MiB / `796,7 MiB/s` framed) em BatchO1 (`~2,8×–2,9×` sobre rANS-16, mantendo `0` código não-`@safe`).

### 10.2. `ExtraBits` Forward 64-bit e `copyMatch` Wildcopy (`@safe` sem Overlap Trap)

- **`ExtraBits` (guarda corrigida `pos + 16 <= extra.length`):** como o primeiro grupo (`llx` + `mlx`, ≤ 37 bits + `bitOff` ≤ 7) avança `pos` em no máximo **5 bytes**, exigir **`pos + 16 <= extra.length`** garante matematicamente que o segundo `load64LE(extra, pos)` (`5 + 8 = 13 <= 16`) nunca saia dos limites da fatia em `@safe` D! As últimas ~2–4 sequências do bloco usam o leitor seguro byte a byte.
- **`copyMatch` Wildcopy e Invariante de Não-Sobreposição do D:**
  - `Window.buf` aloca **32 bytes extras de margem** após o fim de cada bloco.
  - Em `@safe` D, atribuição de fatias sobrepostas dispara `OverlapError` em runtime. Portanto:
    - Cópia rápida de 16 bytes (`dst[o .. o + 16] = dst[from .. from + 16]`) é usada **somente quando `offset >= 16`**.
    - Cópia rápida de 8 bytes (`dst[o .. o + 8] = dst[from .. from + 8]`) é usada quando **`8 <= offset < 16`**.
    - Para **`offset ∈ 1 .. 7`**: expande primeiro o padrão repetido num `ubyte[8] pat` local na stack (sem overlap!) e grava `pat` de 8 em 8 bytes!

### 10.3. Otimizações do Encoder, Bypass Incomprimível e Detector BCJ Seguro

1. **Fast-Bypass para Blocos Incomprimíveis (> 10 GB/s em mídia já comprimida):**
   - Antes de rodar RMF/DP num bloco, amostra 4 fatias de 1 KiB: se a entropia Order-0 > `7,95 bits/byte`, um probe rápido de hash de 4B encontra `< 1%` de colisões e `Delta` não reduz a entropia, emite `ZphBlock.raw` imediatamente em microssegundos.
2. **Heurística BCJ à Prova de Falsos Positivos:**
   - Só ativa `BCJ x86-64` num bloco se a densidade de sítios `E8/E9 .. 00/FF` ≥ 1/256B **e** um *hash sketch* de 1024 entradas mostrar que os alvos convertidos `d25` têm mais colisões (menor entropia) que os deslocamentos originais `v25` (protege UTF-16 e tabelas de zeros).
3. **Match Finders:** tabelas e cadeias de hash (L1–L3), **árvore binária local por Sync Group** (L4) e **RMF paralelo em 2 estágios** + `head2[65536]` (L5–L9). A árvore compara até `niceLen` ou o fim dos dados e limita ao bloco apenas o comprimento emitido; truncar a comparação no fim do bloco quebra a ordem dos nós.
4. **Optimal Parser (L4–L9):** Lazy `reps`, DP **1-arrival** (L4) ou **2-arrival** (L5–L9) + lookahead `match + 1 lit + rep0`, sem truncar `niceLen`, normalização $O(\text{alphabet})$, passes intermediários só-custo, zero alocação GC no hot path e `speedBias`.

### 10.4. Tabela de Níveis

Presets de `v2LevelConfig`; são parâmetros do encoder e não alteram o formato.

| Nível | Window | Sync Group | Match Finder | Parser | `niceLen` / `sufLen` |
|---:|---|---|---|---|---:|
| **1** | 4 MiB | 4 MiB | hash 2-slot | greedy | 64 / - |
| **2** | 2 MiB | 2 MiB | hash chain | lazy1 | 64 / - |
| **3** *(default)* | 4 MiB | 2 MiB | hash chain + `head2` | lazy2 | 64 / - |
| **4** | 8 MiB (árvore: 2 MiB) | 4 MiB | árvore binária local, warm-up de 512 KiB | optimal 1-pass (1-arrival) | 64 / 64 |
| **5** | 16 MiB | 2 MiB | RMF (4/3 passos) | optimal 2-pass (2-arrival) | 96 / 48 |
| **6** | 32 MiB | 2 MiB | RMF (4/3 passos) | optimal 2-pass (2-arrival) | 128 / 64 |
| **7** | 64 MiB | 4 MiB | RMF (16/12 passos) | optimal 2-pass (2-arrival) | 192 / 64 |
| **8** | 64 MiB | 4 MiB | RMF (20/16 passos) | optimal 2-pass (2-arrival) | 192 / 64 |
| **9** | 256 MiB | 4 MiB | RMF (24/20 passos) | optimal 2-pass, 2 tries | 256 / 64 |

---

## 11. Metas Projetadas (Compilado com LDC 1.43 `-O3 -release -mcpu=native`)

| Métrica | ZPH v1 (DMD, 1T) | `zstd -19` (1T) | `xz -6` / `xz -9` (1T) | **ZPH v2 Alvo (LDC 1T / 16T)** |
|---|---|---|---|---|
| **Tamanho — source 40 MB** | 4,59 MB | 4,67 MB | 4,55 / 4,46 MB | **4,45 – 4,52 MB** |
| **Tamanho — binaries 40 MB** | 5,44 MB | 5,90 MB | 5,00 / 5,00 MB | **4,85 – 5,02 MB** |
| **Tamanho — logs 40 MB** | 688 KB (-7) / 723 KB (-9) | 926 KB | 669 / 601 KB | **595 – 640 KB** |
| **Tamanho — mixed 15 MB** | 6,96 MB | 7,04 MB | 6,90 / 6,90 MB | **6,80 – 6,88 MB** |
| **Decompressão (1T)** | 150–330 MB/s | 650–2000 MB/s | 180–700 MB/s | **650 – 1400 MB/s** |
| **Decompressão (MT, 16T)** | *(single-thread)* | *(single-thread)* | ~600–2500 MB/s* | **2.5 – 10+ GB/s** |
| **Compressão L6–L9 (1T)** | 0,8–1,5 MB/s | 2,5–2,9 MB/s | 3,3–4,6 MB/s | **6 – 16 MB/s** |
| **Compressão L6–L9 (16T)** | *(chunks 1M, −3% ratio)* | *(chunks)* | *(chunks)* | **50 – 130 MB/s** *(< 0,004% perda, bit-idêntico a 1T!)* |

---

## 12. Plano de Implementação Incremental

1. **Marco 1 — Build LDC + Tabelas (`zph_table.d`), Motor tANS (`zph_tans.d`) e `ExtraBits` (`zph_extrabits.d`) *(Concluído)*:**
   - Medida a baseline do ZPH v1 com LDC 1.43 vs DMD em fatia de 16 MiB.
   - Implementados `ExtraBitsWriter`/`ExtraBitsReader` (`pos + 16 <= src.length`), normalização $O(\text{alphabet})$, descrições de tabelas alinhadas a byte (`zph_table.d`), e encoder/decoder **4-state Interleaved Forward-LSB tANS** com `ctxMap` pré-assada (`probLog` 5..12, `@safe` puro), fuzzing determinístico de mutação e microbenchmark validando `899–1005 MiB/s`.
2. **Marco 2 — Formato v2 Completo (`zph_v2_format.d`, `zph_v2_dec.d`, `zph_v2_enc.d`):**
   - Filtros bijetivos (`BCJ x86-64` c/ hash sketch, `BCJ ARM64`, `Delta-1/2/4/8`).
   - Literais (`order0`, `subAll`, `subFirst`, `pos4` c/ atalho RLE, `batchO1`, `inlineO1` + `ctxMap`) e Sequências 4-way batch (`LL → ML → OF → Align → ExtraBits` + 7 reps + shift em `ll==0`).
   - `syncPoint`, `SIDX` footer c/ validação anti-DoS, compatibilidade `zipd info` e fuzzer diferencial.
3. **Marco 3 — Optimal Parser v2 + Block Splitter + Fast-Bypass:**
   - Lazy `reps`, 2-arrival DP, `match + 1 lit + rep0`, `head2`, passes só-custo, block splitting adaptativo e fast-bypass para dados incomprimíveis.
4. **Marco 4 — RMF em 2 Estágios + Multi-Thread Completo (`settings.d`, `streaming.d`, `scheduler.d`):**
   - `chunkSize` auto por codec (`64–256 MiB` para ZPH) + propagação de `--threads` para `decompressFile`/`testFile`.
   - RMF paralelo compacto (`uint32[n]`) + fila dinâmica de Sync Groups (`syncPoint`).
   - Descompressão MT com governador `maxMemory` (`SIDX` inter-frame + Sync Groups intra-frame).
5. **Marco 5 — Benchmark Completo e Sintonia Fina:**
   - Comparativo contra ZPH v1, `zstd -3/-19`, `xz -6/-9` e `7z` em `source`, `binaries`, `logs`, `mixed` e incomprimíveis (`lcg-64m.bin`), em 1T e 16T, validando bit-identidade `1T == 16T`.
