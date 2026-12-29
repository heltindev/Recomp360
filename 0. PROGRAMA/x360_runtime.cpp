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

void r360_stub(const char *name, R5900Context *ctx)
{
    static const char *seen[512];  // cada stub aparece uma vez no log
    static unsigned count;
    unsigned i = 0;
    while (i < count && seen[i] != name) i++;
    if (i == count && count < 512 && (seen[count++] = name))
        xsdk_log_write("R360: stub %s a0=%08X a1=%08X ra=%08X", name, (unsigned)GPR_U32(ctx, 4),
                       (unsigned)GPR_U32(ctx, 5), (unsigned)GPR_U32(ctx, 31));
    setV0(ctx, 0);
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
        halt("syscall instalada sem funcao", overrides[n]);
        return;
    }
    if (n == 0x3C) setV0(ctx, a1 == 0xFFFFFFFFu ? PS2_RAM_SIZE - 16 : a1 + a2);  // SetupThread
    else if (n == 0x3D) setV0(ctx, a1 == 0xFFFFFFFFu ? PS2_RAM_SIZE - 0x10000 : a0 + a1);  // SetupHeap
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
