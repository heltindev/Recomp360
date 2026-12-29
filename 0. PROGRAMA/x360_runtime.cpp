// Runtime de DIAGNOSTICO para o Xbox 360: carrega o ELF, executa o codigo recompilado e
// registra o que falta. Sem GS/VU/IOP/threads: nao e jogavel.
#include <cstring>
#include <bit>
#include "ps2_runtime_macros.h"
#include "ps2_runtime.h"
extern "C" {
#include "xsdk/log.h"
#include "xsdk/kernel.h"
}

extern const uint32_t g_ps2RecompiledFunctionTableBase, g_ps2RecompiledFunctionTableEnd;
extern PS2Runtime::RecompiledFunction g_ps2RecompiledFunctionTable[];
extern "C" const uint8_t game_elf[];

static uint8_t rdram[PS2_RAM_SIZE] __attribute__((aligned(16)));
static uint8_t scratch[0x4000] __attribute__((aligned(16)));
static bool halted;
static uint32_t checkpoints, lastTarget, logged;

static void halt(const char *why, uint32_t a)
{
    if (!halted) xsdk_log_write("R360: PAROU: %s 0x%08X (ultimo alvo 0x%08X)", why, (unsigned)a, (unsigned)lastTarget);
    halted = true;
}
static void setV0(R5900Context *ctx, uint32_t v) { SET_GPR_S32(ctx, 2, (int32_t)v); }

// Le setores de 2048 bytes de game:\disc.iso (ao lado do .xex) para a RDRAM.
static bool readDisc(uint32_t lbn, uint32_t sectors, uint32_t dest, void *buf = nullptr)
{
    static HANDLE file;
    static bool tried, ok;
    IO_STATUS_BLOCK io = {};
    if (!tried) {
        tried = true;
        static const char path[] = "game:\\disc.iso";
        ANSI_STRING s = {sizeof path - 1, sizeof path, path};
        OBJECT_ATTRIBUTES oa = {(HANDLE)0xFFFFFFFDu, &s, 0x40};
        ok = NtCreateFile(&file, 0x80000000u | SYNCHRONIZE, &oa, &io, nullptr, FILE_ATTRIBUTE_NORMAL,
                          FILE_SHARE_READ, FILE_OPEN,
                          FILE_SYNCHRONOUS_IO_NONALERT | FILE_NON_DIRECTORY_FILE) >= 0;
        xsdk_log_write("R360: disc.iso %s", ok ? "aberta" : "NAO abriu");
    }
    const uint32_t d = dest & PS2_RAM_MASK;
    if (!ok || (!buf && sectors > (PS2_RAM_SIZE - d) / 2048)) return false;
    const uint64_t offset = uint64_t(lbn) * 2048;
    const NTSTATUS st = NtReadFile(file, 0, nullptr, nullptr, &io, buf ? buf : rdram + d, sectors * 2048, &offset);
    static unsigned lines;
    if (lines++ < 60)
        xsdk_log_write("R360: leu setor %u x%u -> %08X status %08X", (unsigned)lbn, (unsigned)sectors,
                       (unsigned)dest, (unsigned)st);
    return st >= 0;
}

// sceCdSearchFile: procura "\DIR\ARQ.EXT;1" no ISO9660 e preenche lsn, size e nome.
static bool searchDisc(uint8_t *out, uint32_t path)
{
    static uint8_t sec[2048];
    path &= PS2_RAM_MASK;
    if (path + 256 > PS2_RAM_SIZE) return false;
    if (!readDisc(16, 1, 0x1000u, sec)) return false;
    uint8_t rec[34];
    std::memcpy(rec, sec + 156, 34);  // registro do diretorio raiz
    const char *p = (const char *)(rdram + path);
    const char *end = p + 255;
    for (;;) {
        while (p < end && (*p == '\\' || *p == '/')) p++;
        unsigned n = 0;
        while (p + n < end && p[n] && p[n] != '\\' && p[n] != '/' && p[n] != ';') n++;
        if (!n) return false;
        uint32_t lbn, size;
        std::memcpy(&lbn, rec + 2, 4);  // campos little-endian da ISO
        std::memcpy(&size, rec + 10, 4);
        lbn = std::byteswap(lbn);
        size = std::byteswap(size);
        bool found = false;
        for (uint32_t s = 0; !found && s < (size + 2047) / 2048; s++) {
            if (!readDisc(lbn + s, 1, 0x1000u, sec)) return false;
            for (unsigned o = 0; o + 34 <= 2048 && sec[o] >= 34 && o + sec[o] <= 2048; o += sec[o]) {
                const uint8_t *name = sec + o + 33;
                unsigned len = sec[o + 32];
                if (o + 33 + len > 2048) break;
                unsigned base = 0;
                while (base < len && name[base] != ';') base++;
                if (base != n) continue;
                unsigned i = 0;
                while (i < n && (name[i] | 0x20) == ((uint8_t)p[i] | 0x20)) i++;
                if (i != n) continue;
                std::memcpy(rec, sec + o, 34);
                found = true;
                const char *next = p + n;
                while (next < end && *next && *next != '\\' && *next != '/') next++;
                if (!*next) {  // ultimo componente: e o arquivo
                    std::memcpy(out, rec + 2, 4);
                    std::memcpy(out + 4, rec + 10, 4);
                    std::memset(out + 8, 0, 16);
                    std::memcpy(out + 8, name, len < 15 ? len : 15);
                    return true;
                }
                p = next;
                break;
            }
        }
        if (!found) return false;
    }
}

// Arquivos do disco abertos pelo jogo (sceOpen/sceLseek/sceRead/sceClose).
static struct { bool used; uint32_t lbn, size, pos; } fds[16];

static int32_t discFile(const char *name, R5900Context *ctx)
{
    const uint32_t a0 = GPR_U32(ctx, 4), a1 = GPR_U32(ctx, 5), a2 = GPR_U32(ctx, 6);
    if (std::strcmp(name, "sceOpen") == 0) {
        uint32_t path = a0 & PS2_RAM_MASK;
        for (unsigned i = 0; i < 16 && path + i < PS2_RAM_SIZE && rdram[path + i]; i++)
            if (rdram[path + i] == ':') { path += i + 1; break; }
        uint8_t info[32];
        if (!searchDisc(info, path)) return -1;
        for (int i = 0; i < 16; i++)
            if (!fds[i].used) {
                uint32_t lbn, size;
                std::memcpy(&lbn, info, 4);
                std::memcpy(&size, info + 4, 4);
                fds[i] = {true, std::byteswap(lbn), std::byteswap(size), 0};
                return i + 3;
            }
        return -1;
    }
    if (a0 < 3 || a0 >= 19 || !fds[a0 - 3].used) return -1;
    auto &f = fds[a0 - 3];
    if (std::strcmp(name, "sceClose") == 0) { f.used = false; return 0; }
    if (std::strcmp(name, "sceLseek") == 0) {
        const uint32_t base = a2 == 1 ? f.pos : a2 == 2 ? f.size : 0;
        f.pos = base + a1;
        return (int32_t)f.pos;
    }
    static uint8_t sec[2048];
    const uint32_t d = a1 & PS2_RAM_MASK;
    uint32_t n = f.pos < f.size ? f.size - f.pos : 0;
    if (a2 < n) n = a2;
    if (n > PS2_RAM_SIZE - d) return -1;
    for (uint32_t done = 0; done < n;) {
        const uint32_t off = f.pos % 2048;
        uint32_t chunk = 2048 - off;
        if (chunk > n - done) chunk = n - done;
        if (!readDisc(f.lbn + f.pos / 2048, 1, 0, sec)) return -1;
        std::memcpy(rdram + d + done, sec + off, chunk);
        done += chunk;
        f.pos += chunk;
    }
    return (int32_t)n;
}

void r360_stub(const char *name, R5900Context *ctx)
{
    static const char *seen[512];  // cada stub aparece uma vez no log
    static unsigned count;
    unsigned i = 0;
    while (i < count && seen[i] != name) i++;
    if (i == count && count < 512 && (seen[count++] = name))
        xsdk_log_write("R360: stub %s a0=%08X a1=%08X ra=%08X", name, (unsigned)GPR_U32(ctx, 4),
                       (unsigned)GPR_U32(ctx, 5), (unsigned)GPR_U32(ctx, 31));
    uint32_t ret = 0;
    if (std::strcmp(name, "sceSifRebootIop") == 0 || std::strcmp(name, "sceSifSyncIop") == 0 ||
        std::strcmp(name, "sceSifIsAliveIop") == 0)
        ret = 1;
    else if (std::strcmp(name, "sceCdDiskReady") == 0)
        ret = 2;  // SCECdComplete
    else if (std::strcmp(name, "sceSifBindRpc") == 0) {
        // Simulado (nao ha IOP): marca client->server (offset 36) como ligado.
        const uint32_t server = std::byteswap(uint32_t(1));
        const uint32_t cd = GPR_U32(ctx, 4) & PS2_RAM_MASK;
        if (cd + 40 <= PS2_RAM_SIZE) std::memcpy(rdram + cd + 36, &server, 4);
    }
    else if (std::strcmp(name, "sceCdRead") == 0) {  // a0=setor a1=quantidade a2=destino
        ret = readDisc(GPR_U32(ctx, 4), GPR_U32(ctx, 5), GPR_U32(ctx, 6)) ? 1 : 0;
    }
    else if (std::strcmp(name, "sceCdSearchFile") == 0 || std::strcmp(name, "sceCdLayerSearchFile") == 0) {
        const uint32_t fp = GPR_U32(ctx, 4) & PS2_RAM_MASK;
        ret = fp + 32 <= PS2_RAM_SIZE && searchDisc(rdram + fp, GPR_U32(ctx, 5)) ? 1 : 0;
    }
    else if (std::strcmp(name, "sceOpen") == 0 || std::strcmp(name, "sceClose") == 0 ||
             std::strcmp(name, "sceLseek") == 0 || std::strcmp(name, "sceRead") == 0) {
        ret = (uint32_t)discFile(name, ctx);
    }
    else if (std::strcmp(name, "sceSifCallRpc") == 0) {
        // Simulado, so para este jogo: versao 3.0 do 989snd (cliente 0x75C7E0, funcao 1).
        const uint32_t recv = GPR_U32(ctx, 9) & PS2_RAM_MASK;
        if (GPR_U32(ctx, 4) == 0x0075C7E0u && GPR_U32(ctx, 5) == 1 && recv + 4 <= PS2_RAM_SIZE) {
            const uint32_t version = std::byteswap(uint32_t(0x300));
            std::memcpy(rdram + recv, &version, 4);
        }
    }
    else if (std::strcmp(name, "sceSifCheckStatRpc") == 0) {
        // Simulado: o IOP marcaria com -1 o inicio e o fim do buffer de retorno
        // (ponteiro em 0x276BF8, quantidade em 0x276BFC; ver sub_001FEF78).
        uint32_t buf, count;
        std::memcpy(&buf, rdram + 0x276BF8, 4);
        std::memcpy(&count, rdram + 0x276BFC, 4);
        buf = std::byteswap(buf) & PS2_RAM_MASK;
        count = std::byteswap(count);
        if (buf && count < 1024 && buf + (count + 2) * 4 <= PS2_RAM_SIZE) {
            std::memset(rdram + buf, 0xFF, 4);
            std::memset(rdram + buf + (count + 1) * 4, 0xFF, 4);
        }
    }
    else if (std::strcmp(name, "write") == 0 || std::strcmp(name, "memset") == 0 ||
             std::strcmp(name, "memcpy") == 0 || std::strcmp(name, "memmove") == 0) {
        const uint32_t a0 = GPR_U32(ctx, 4), a1 = GPR_U32(ctx, 5), n = GPR_U32(ctx, 6);
        const uint32_t d = a0 & PS2_RAM_MASK, s = a1 & PS2_RAM_MASK;
        const bool dok = a0 < 0x70000000u && n <= PS2_RAM_SIZE - d;
        const bool sok = a1 < 0x70000000u && n <= PS2_RAM_SIZE - s;
        if (name[0] == 'w') {  // devolve o total, senao o jogo tenta de novo para sempre
            static unsigned lines;
            if (sok && lines++ < 100)
                xsdk_log_write("R360: jogo: %.*s", (int)(n < 200 ? n : 200), (const char *)(rdram + s));
            static bool dumped;
            if (sok && !dumped && n > 9 && std::memcmp(rdram + s, "assertion", 9) == 0) {
                dumped = true;  // primeiro assert: enderecos de codigo na pilha do jogo
                const uint32_t sp = GPR_U32(ctx, 29) & PS2_RAM_MASK;
                unsigned found = 0;
                for (uint32_t p = sp; p + 4 <= PS2_RAM_SIZE && p < sp + 0x2000 && found < 24; p += 4) {
                    uint32_t v;
                    std::memcpy(&v, rdram + p, 4);
                    v = std::byteswap(v);
                    if (v >= 0x100008u && v < 0x290000u && !(v & 3) && ++found)
                        xsdk_log_write("R360: pilha +%04X = %08X", (unsigned)(p - sp), (unsigned)v);
                }
            }
            ret = n;
        } else {
            if (name[3] == 's' && dok) std::memset(rdram + d, (int)(a1 & 0xFF), n);
            else if (name[3] != 's' && dok && sok) std::memmove(rdram + d, rdram + s, n);
            else xsdk_log_write("R360: %s fora da RDRAM %08X %08X %u", name, (unsigned)a0, (unsigned)a1, (unsigned)n);
            ret = a0;
        }
    }
    setV0(ctx, ret);
}

static PS2Runtime::RecompiledFunction find(uint32_t pc)
{
    if (pc < g_ps2RecompiledFunctionTableBase || pc >= g_ps2RecompiledFunctionTableEnd || (pc & 3)) return nullptr;
    return g_ps2RecompiledFunctionTable[(pc - g_ps2RecompiledFunctionTableBase) / 4];
}

bool PS2Runtime::eeCheckpointDue(uint32_t) noexcept
{
    if (++checkpoints > 20000000u) halt("laco longo demais (orcamento)", checkpoints);
    return halted;
}

bool PS2Runtime::dispatchGuestBranch(uint8_t *ram, R5900Context *ctx, uint32_t target, uint32_t,
                                     uint32_t fallthrough, GuestBranchKind kind, const char *)
{
    ctx->pc = target;
    lastTarget = target;
    if (eeCheckpointDue(1)) return false;
    if (kind != GuestBranchKind::DirectCall && kind != GuestBranchKind::IndirectCall) return false;
    RecompiledFunction fn = find(target);
    static unsigned asserts;
    if (target == 0x252778u && asserts < 3) {  // assert do jogo: quem chamou?
        asserts++;
        xsdk_log_write("R360: assert chamado ra=%08X a0=%08X a1=%08X s0=%08X", (unsigned)GPR_U32(ctx, 31),
                       (unsigned)GPR_U32(ctx, 4), (unsigned)GPR_U32(ctx, 5), (unsigned)GPR_U32(ctx, 16));
    }
    if (!fn) { halt("funcao nao recompilada", target); return false; }
    static int depth;
    if (depth > 200) { halt("pilha de chamadas funda demais", target); return false; }
    depth++;
    fn(ram, ctx, this);
    depth--;
    if (halted || ctx->pc == 0u) return false;
    if (ctx->pc == target) ctx->pc = fallthrough;
    return ctx->pc == fallthrough;
}

// Tabela de syscalls do kernel do EE: o crt da Sony instala rotinas e depois
// procura a propria tabela na memoria, entao ela precisa existir na RDRAM.
static uint32_t overrides[256];
static void poke32le(uint32_t addr, uint32_t v)
{
    v = std::byteswap(v);
    std::memcpy(rdram + addr, &v, 4);
}

void PS2Runtime::handleSyscall(uint8_t *ram, R5900Context *ctx, uint32_t id)
{
    uint32_t n = id ? id : GPR_U32(ctx, 3);
    const uint32_t a0 = GPR_U32(ctx, 4), a1 = GPR_U32(ctx, 5), a2 = GPR_U32(ctx, 6);
    if (logged++ < 400) xsdk_log_write("R360: syscall 0x%X a0=%08X a1=%08X", (unsigned)n, (unsigned)a0, (unsigned)a1);
    if (n == 0x74) {  // SetSyscall
        if (a0 < 256) { overrides[a0] = a1; poke32le(0x11F80u + a0 * 4, a1); }
        setV0(ctx, 0);
        return;
    }
    if (n < 256 && overrides[n]) {  // rotina instalada pelo proprio jogo
        if (auto fn = find(overrides[n])) {
            const uint32_t pc = ctx->pc;
            ctx->pc = overrides[n];
            fn(ram, ctx, this);
            ctx->pc = pc;
            return;
        }
        if (overrides[n] & 0x80000000u) {  // codigo copiado para o kernel: nao recompilado
            if (logged++ < 400) xsdk_log_write("R360: stub de kernel 0x%X em %08X", (unsigned)n, (unsigned)overrides[n]);
            setV0(ctx, 0);
            return;
        }
        halt("syscall instalada sem funcao", overrides[n]);
        return;
    }
    static uint32_t heapEnd = PS2_RAM_SIZE - 0x10000;  // abaixo da pilha
    if (n == 0x3D) {  // SetupHeap(inicio, tamanho); tamanho -1 = ate a pilha
        if (a1 != 0xFFFFFFFFu) heapEnd = a0 + a1;
        xsdk_log_write("R360: heap %08X..%08X", (unsigned)a0, (unsigned)heapEnd);
        setV0(ctx, heapEnd);
    } else if (n == 0x3E) setV0(ctx, heapEnd);  // EndOfHeap: 0 fazia o malloc falhar
    else if (n == 0x3C) setV0(ctx, a1 == 0xFFFFFFFFu ? PS2_RAM_SIZE - 16 : a1 + a2);  // SetupThread
    else setV0(ctx, 0);
}
void PS2Runtime::handleBreak(uint8_t *, R5900Context *ctx) { halt("BREAK", ctx->pc); }
void PS2Runtime::SignalException(R5900Context *ctx, PS2Exception) { halt("excecao", ctx->pc); }
void PS2Runtime::executeVU0Microprogram(uint8_t *, R5900Context *, uint32_t a) { halt("microprograma VU0", a); }
void PS2Runtime::clearLLBit(R5900Context *) {}

// Enderecos especiais: so o scratchpad funciona; o resto (E/S) le 0.
static uint8_t *special(uint32_t a, uint32_t size)
{
    if ((a >> 28) == 7 && (a & 0x3FFF) + size <= sizeof scratch) return scratch + (a & 0x3FFF);
    if (logged++ < 400) xsdk_log_write("R360: E/S nao emulada em %08X", (unsigned)a);
    return nullptr;
}
template <class T> static T load(uint32_t a)
{
    T v = 0;
    if (uint8_t *p = special(a, sizeof v)) std::memcpy(&v, p, sizeof v);
    return std::byteswap(v);
}
template <class T> static void store(uint32_t a, T v)
{
    v = std::byteswap(v);
    if (uint8_t *p = special(a, sizeof v)) std::memcpy(p, &v, sizeof v);
}
uint8_t PS2Runtime::Load8(uint8_t *, R5900Context *, uint32_t a) { return load<uint8_t>(a); }
uint16_t PS2Runtime::Load16(uint8_t *, R5900Context *, uint32_t a) { return load<uint16_t>(a); }
uint32_t PS2Runtime::Load32(uint8_t *, R5900Context *, uint32_t a) { return load<uint32_t>(a); }
uint64_t PS2Runtime::Load64(uint8_t *, R5900Context *, uint32_t a) { return load<uint64_t>(a); }
__m128i PS2Runtime::Load128(uint8_t *, R5900Context *, uint32_t a)
{
    // Por metades de 64 bits little-endian: memcpy cru inverteria as lanes no BE.
    uint64_t lo = 0, hi = 0;
    if (uint8_t *p = special(a & ~15u, 16)) { std::memcpy(&lo, p, 8); std::memcpy(&hi, p + 8, 8); }
    return _mm_set_epi64x((int64_t)std::byteswap(hi), (int64_t)std::byteswap(lo));
}
void PS2Runtime::Store8(uint8_t *, R5900Context *, uint32_t a, uint8_t v) { store(a, v); }
void PS2Runtime::Store16(uint8_t *, R5900Context *, uint32_t a, uint16_t v) { store(a, v); }
void PS2Runtime::Store32(uint8_t *, R5900Context *, uint32_t a, uint32_t v) { store(a, v); }
void PS2Runtime::Store64(uint8_t *, R5900Context *, uint32_t a, uint64_t v) { store(a, v); }
void PS2Runtime::Store128(uint8_t *, R5900Context *, uint32_t a, __m128i v)
{
    uint64_t lo = std::byteswap((uint64_t)_mm_extract_epi64(v, 0));
    uint64_t hi = std::byteswap((uint64_t)_mm_extract_epi64(v, 1));
    if (uint8_t *p = special(a & ~15u, 16)) { std::memcpy(p, &lo, 8); std::memcpy(p + 8, &hi, 8); }
}

static uint32_t le32(const uint8_t *p) { uint32_t v; std::memcpy(&v, p, 4); return std::byteswap(v); }

int main()
{
    xsdk_log_set_dbgprint(true);  // sem isto o log nao aparece no Xenia
    xsdk_log_write("R360: inicio (diagnostico Downhill)");
    poke32le(0x2F0u, 0x8001u);  // onde o kernel real guarda o endereco da tabela
    poke32le(0x2F8u, 0x1F80u);
    const uint32_t entry = le32(game_elf + 24), phoff = le32(game_elf + 28);
    const unsigned phnum = game_elf[44] | game_elf[45] << 8;
    for (unsigned i = 0; i < phnum; i++) {
        const uint8_t *ph = game_elf + phoff + i * 32;
        const uint32_t off = le32(ph + 4), addr = le32(ph + 8) & PS2_RAM_MASK, size = le32(ph + 16);
        if (le32(ph) == 1 && addr + size <= PS2_RAM_SIZE) std::memcpy(rdram + addr, game_elf + off, size);
    }
    alignas(PS2Runtime) static unsigned char self[sizeof(PS2Runtime)];
    PS2Runtime *rt = reinterpret_cast<PS2Runtime *>(self);
    static R5900Context ctx;
    std::memset(&ctx, 0, sizeof ctx);
    ctx.pc = entry;
    xsdk_log_write("R360: entrada 0x%08X, funcao %s", (unsigned)entry, find(entry) ? "encontrada" : "AUSENTE");
    uint32_t steps = 0;
    while (!halted && ctx.pc) {
        auto fn = find(ctx.pc);
        if (!fn) { halt("sem funcao para o PC", ctx.pc); break; }
        lastTarget = ctx.pc;
        fn(rdram, &ctx, rt);
        if (++steps > 5000000u) halt("muitos retornos ao laco principal", ctx.pc);
    }
    xsdk_log_write("R360: fim, pc=0x%08X passos=%u; Back sai", (unsigned)ctx.pc, (unsigned)steps);
    for (;;) {
        INPUT_STATE in = {};
        if (XamInputGetState(0, 0, &in) == ERROR_SUCCESS && (in.gamepad.buttons & INPUT_GAMEPAD_BACK)) break;
    }
    return 0;
}
