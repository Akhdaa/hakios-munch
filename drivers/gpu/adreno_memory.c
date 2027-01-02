/*
 * Memory the GPU block reaches: the SMMU in front of it, page tables of ours, and the blocks of memory that the GMU and the 3D core see
 * at addresses of their own.
 */
#include "adreno.h"

/* ---- steps 8 and 9: the SMMU --------------------------------------------------------------------------- */

/*
 * dt: kgsl-smmu@3da0000 (qcom,qsmmu-v500: an Arm MMU-500), 0x20000 long, with "qcom,skip-init":
 * the vendor's driver leaves its stream table as it finds it. Its streams (dt: qcom,kgsl-iommu
 * and qcom,gmu, "iommus"): 0 the GPU, 1 its low-priority twin, 2 secure content, 5 the GMU.
 * The global registers here are the ones the hypervisor imitates; offsets: arm-smmu.h.
 */
struct block adreno_smmu = { "smmu", 0, 0x20000 };                      /* soc: adreno { } smmu */
#define SMMU_IDR2               0x028
#define SMMU_IDR7               0x03c

static uint32_t smmu_page, smmu_pages, smmu_contexts, smmu_matches;

/*
 * SM8250 (Kona) LLCC GPU cache slices (port of xiongnemo/hakios-alioth27 a8c78cbd,
 * a4db4bb8, 047a27ed, b6d3a1bd). Opt-in (gpu_llc=0 by default): inspect banks read-only
 * first with gpu_llc_probe=1 before enabling gpu_llc=1 on a board.
 */
#define KLL_BANKS               4u
#define KLL_BANK(n)             (0x09200000u + 0x80000u * (n))
#define KLL_BCAST               0x09600000u
#define KLL_VERSION             0x30000u
#define KLL_STATUS              0x3000cu
#define KLL_ACT(i)              (0x1000u * (i))
#define KLL_STATE(i)            (KLL_ACT(i) + 4u)
#define KLL_A0(i)               (0x21000u + 8u * (i))
#define KLL_A1(i)               (KLL_A0(i) + 4u)
#define KLL_DIS                 0x21f00u
#define KLL_PCB                 0x21f04u
#define KLL_WRSC                0x21f20u
#define KLL_SLICES              (3u << 11)
#define KLL_IDS                 0x00c6318cu     /* five copies of slice 12 */
#define KLL_ID_MASK             0x01ffffffu
#define GBIF_SCACHE_CNTL1       (4 * 0x02)
#define KLL_NWA                 0xe4u           /* MAIR1 attr 4: outer WB-NWA, inner NC */
#define KLL_INDEX               (4ull << 2)
#define KLL_PAGES_PER_CHUNK     8192u
#define KLL_OWNED               0x8000u

struct kll_snapshot {
	uint32_t control[2], state[2], a0[2], a1[2];
	uint32_t dis, pcb, wrsc;
};

static vm_offset_t kll_bank[KLL_BANKS], kll_bc;
static uint16_t *kll_refs[2048];                /* 36-bit PA refcounts */
static bool kll_mair, kll_mapping, kll_tlb_failed;
uint64_t adreno_kll_pages;

static struct {
	struct kll_snapshot saved;
	uint32_t route, started;
	bool changed, routed, online, poisoned, dis_attempted;
} kll;

static bool
kll_ref(uint64_t phys, bool owned, bool add)
{
	if ((phys & 4095) || (phys >> 36)) {
		return false;
	}
	uint16_t **chunk = &kll_refs[phys >> 25];
	if (*chunk == NULL && add) {
		vm_offset_t mem = 0;
		if (kmem_alloc(kernel_map, &mem, KLL_PAGES_PER_CHUNK * sizeof(uint16_t),
		    KMA_KOBJECT | KMA_ZERO | KMA_DATA, VM_KERN_MEMORY_IOKIT) == KERN_SUCCESS) {
			*chunk = (uint16_t *)mem;
		}
	}
	if (*chunk == NULL) {
		return false;
	}
	uint16_t *r = &(*chunk)[(phys >> 12) % KLL_PAGES_PER_CHUNK];
	if (add) {
		if (kll_tlb_failed || (owned && *r != 0) || *r >= KLL_OWNED - 1) {
			return false;
		}
		*r = owned ? KLL_OWNED : (uint16_t)(*r + 1u);
	} else {
		if (*r == 0 || (*r == KLL_OWNED) != owned) {
			return false;
		}
		*r = owned ? 0 : (uint16_t)(*r - 1u);
	}
	return true;
}

bool
adreno_kll_mapping_active(void)
{
	return kll_mapping;
}

void
adreno_kll_note_tlb_fail(void)
{
	if (kll_mapping && !kll_tlb_failed) {
		kll_tlb_failed = true;
		printf("gpu-llc: TLB sync failed, quarantine=1\n");
	}
}

bool
darwin_gpu_llc_quarantined(void)
{
	return kll_tlb_failed || kll.poisoned;
}

/* The layout of the SMMU's register space from its ID registers; false if it is not what the device tree says. */
bool
adreno_smmu_layout(void)
{
	uint32_t idr0 = get(&adreno_smmu, "idr0", SMMU_IDR0), idr1 = get(&adreno_smmu, "idr1", SMMU_IDR1);

	smmu_page = idr1 >> 31 ? 0x10000 : 0x1000;
	smmu_pages = 2u << (idr1 >> 28 & 7);
	smmu_contexts = idr1 & 0xff;
	smmu_matches = idr0 & 0xff;
	step_say("SMMU: %u stream match registers, %u contexts, %u pages of %#x before the contexts' own\n", smmu_matches,
	    smmu_contexts, smmu_pages, smmu_page);
	if (adreno_is_a650()) {
		adreno_smmu.size = 0x10000;
	}
	if (2 * smmu_pages * smmu_page != adreno_smmu.size) {
		step_say("that makes %#x of registers, the device tree says %#x: not reading further\n",
		    2 * smmu_pages * smmu_page, adreno_smmu.size);
		return false;
	}
	return true;
}

bool
adreno_step_smmu(void)
{
	if (!adreno_cx_ready()) {
		return false;
	}
	announce("read the ID registers of the GPU's SMMU: global registers, which the hypervisor answers for");
	if (!adreno_smmu_layout()) {
		return false;
	}
	get(&adreno_smmu, "idr2", SMMU_IDR2);
	get(&adreno_smmu, "idr7", SMMU_IDR7);
	get(&adreno_smmu, "scr0", SMMU_SCR0);
	get(&adreno_smmu, "sgfsr", SMMU_SGFSR);

	announce("read the SMMU's stream table and the kinds of its contexts, as the boot loader and hypervisor left them");
	for (uint32_t i = 0; i < smmu_matches && i < 16; i++) {
		get(&adreno_smmu, "smr", SMMU_SMR(i));
		get(&adreno_smmu, "s2cr", SMMU_S2CR(i));
	}
	for (uint32_t i = 0; i < smmu_contexts && i < 16; i++) {
		get(&adreno_smmu, "cbar", smmu_page + SMMU_CBAR(i));
	}
	return true;
}

/*
 * Only context 0, the one both the vendor's driver and Linux give the GPU itself: of the others
 * at least one belongs to TrustZone (secure content), and not all can be expected to answer.
 */
bool
adreno_step_smmu_context(void)
{
	uint32_t context;

	if (!adreno_cx_ready()) {
		return false;
	}
	announce("read translation context 0 of the SMMU: registers of the hardware itself, not the hypervisor's");
	if (!adreno_smmu_layout()) {
		return false;
	}
	context = smmu_pages * smmu_page;
	get(&adreno_smmu, "cb0 sctlr", context + SMMU_CB_SCTLR);
	get(&adreno_smmu, "cb0 ttbr0, low", context + SMMU_CB_TTBR0);
	get(&adreno_smmu, "cb0 ttbr0, high", context + SMMU_CB_TTBR0 + 4);
	get(&adreno_smmu, "cb0 tcr", context + SMMU_CB_TCR);
	get(&adreno_smmu, "cb0 fsr", context + SMMU_CB_FSR);
	return true;
}

/* ---- memory the GPU block reaches ------------------------------------------------------------------- */

/*
 * Whatever in the GPU block reads or writes memory -- the GMU's processor, later the 3D core --
 * does it through the SMMU, which makes of the address it uses ("the GPU's address" below) a
 * physical one by walking page tables of ours, as a processor's MMU does: here always three
 * levels of 4K pages, 39 bits of address (dt: qcom,use-3-lvl-tables). The SMMU has seven such
 * translations ("contexts") and a table of which stream of requests -- 0 is the 3D core, 5 the
 * GMU (dt: iommus) -- goes through which. Formats and the order of programming: Linux
 * drivers/iommu/io-pgtable-arm.c and arm-smmu.c.
 */
#define SMMU_S2CR_FAULT         (2u << 16)
#define SMMU_SMR_VALID          (1u << 31)
#define SMMU_STREAM_MASK        0x400           /* dt: the second cell of every "iommus" of this SMMU */
#define SMMU_SCTLR_ON           (1u << 0 | 1u << 1 | 1u << 2 | 1u << 5 | 1u << 12) /* on; faults recorded, no interrupt */

/* Push what this processor has written to a stretch of memory out of its cache, and forget it: the GPU block reads memory. */
void
adreno_to_memory(vm_offset_t start, vm_size_t size)
{
	darwin_cache_flush(start, start + size);
	darwin_barrier();
}

/*
 * Boot-arg gpu_full_tables=1 lets the shared 3D context grow to 1804 SMMU tables on demand
 * (the A650 default, ~48 KiB for the index plus up to 3120 KiB for extra leaf tables), covering
 * the entire 3.5 GiB client VA range (1792 leaves + root/L2/ring/scratch) where 1024 tables ran
 * out on heavy compositing and MetalCheck workloads. Override with gpu_full_tables=0.
 */
void
adreno_core_table_setup(void)
{
	uint32_t full = 0;
	vm_offset_t mem = 0;

	if (adreno_core_space.tables != NULL) {
		return;
	}
	if (!PE_parse_boot_argn("gpu_full_tables", &full, sizeof(full))) {
		full = adreno_is_a650() ? 1 : 0;
	}
	if (full != 1) {
		return;
	}
	if (kmem_alloc(kernel_map, &mem, round_page(CORE_FULL_TABLES * sizeof(struct gpu_table)),
	    KMA_KOBJECT | KMA_ZERO | KMA_DATA, VM_KERN_MEMORY_IOKIT) != KERN_SUCCESS || mem == 0) {
		printf("adreno: gpu_full_tables=1: no memory for the index, keeping %u tables\n", SPACE_TABLES);
		return;
	}
	adreno_core_space.tables = (struct gpu_table *)mem;
	adreno_core_space.table_limit = CORE_FULL_TABLES;
	printf("adreno: gpu_full_tables=1: 3D table limit %u, index %u bytes\n",
	    adreno_core_space.table_limit, (unsigned)(CORE_FULL_TABLES * sizeof(struct gpu_table)));
}

uint64_t *
adreno_space_new_table(struct gpu_space *space)
{
	static vm_offset_t spare;
	static unsigned spare_left;
	uint64_t *table;

	if (space->tables == NULL) {
		space->tables = space->original;
		space->table_limit = SPACE_TABLES;
	}
	if (space->table_count >= space->table_limit) {
		space->map_failure = "table-limit";
		space->table_kr = 0;
		return NULL;
	}
	if (spare_left == 0) {
		int kr = kmem_alloc(kernel_map, &spare, PAGE_SIZE, KMA_KOBJECT | KMA_ZERO | KMA_DATA, VM_KERN_MEMORY_IOKIT);

		if (kr != KERN_SUCCESS) {
			space->map_failure = "table-alloc";
			space->table_kr = kr;
			return NULL;
		}
		spare_left = PAGE_SIZE / 4096;
	}
	table = (uint64_t *)(spare + PAGE_SIZE - 4096 * spare_left--);
	space->tables[space->table_count].phys = kvtophys((vm_offset_t)table);
	/*
	 * (zeroed in this processor's cache: memory under it holds whatever was there before. Once an entry leads here
	 * the SMMU reads that, so it goes out with the next commit even if nothing is ever written into it -- a mapping
	 * that fails at the level below leaves it so)
	 */
	space->tables[space->table_count].changed = true;
	space->tables[space->table_count++].table = table;
	if (space->table_count == SPACE_TABLES + 1) {
		printf("adreno: gpu_full_tables=1: first table beyond the old limit (%u/%u)\n", space->table_count, space->table_limit);
	}
	return table;
}

/* An entry of one of the tables has been written: that table is to go out to memory. */
static void
space_changed(struct gpu_space *space, const uint64_t *entry)
{
	if ((uintptr_t)entry - (uintptr_t)space->tables[space->last_changed].table < 4096) {
		space->tables[space->last_changed].changed = true;      /* page after page of one buffer */
		return;
	}
	for (uint32_t i = space->table_count; i-- > 0;) {
		if ((uintptr_t)entry - (uintptr_t)space->tables[i].table < 4096) {
			space->tables[i].changed = true;
			space->last_changed = i;
			return;
		}
	}
}

/* The SMMU reads the tables from memory, not from this processor's cache. */
void
adreno_space_commit(struct gpu_space *space)
{
	for (uint32_t i = 0; i < space->table_count; i++) {
		if (space->tables[i].changed) {
			adreno_to_memory((vm_offset_t)space->tables[i].table, 4096);
			space->tables[i].changed = false;
		}
	}
}

/* The table an entry of a higher table leads to; made if the entry is empty. */
static uint64_t *
space_next(struct gpu_space *space, uint64_t *entry, bool make)
{
	uint64_t *table;

	if (*entry & 1) {
		for (uint32_t i = 0; i < space->table_count; i++) {
			if (space->tables[i].phys == (*entry & PTE_ADDRESS)) {
				return space->tables[i].table;
			}
		}
		if (make) {
			space->map_failure = "table-lookup";
			space->table_kr = 0;
		}
		return NULL;
	}
	if (!make) {
		return NULL;
	}
	table = adreno_space_new_table(space);
	if (table != NULL) {
		*entry = kvtophys((vm_offset_t)table) | PTE_TABLE;
		space_changed(space, entry);
	}
	return table;
}

/* One 4K page; with phys and attributes 0, none there any more (an address without tables had none: none are made for it). */
bool
adreno_space_map(struct gpu_space *space, uint64_t address, uint64_t phys, uint64_t attributes)
{
	bool unmap = phys == 0 && attributes == 0;
	uint64_t *level2, *level3;

	if (!unmap) {
		space->map_failure = NULL;
		space->table_kr = 0;
	}
	if (address >> 39) {
		if (!unmap) {
			space->map_failure = "address-range";
		}
		return false;
	}
	if (space->root == NULL && (unmap || (space->root = adreno_space_new_table(space)) == NULL)) {
		return unmap;
	}
	level2 = space_next(space, &space->root[address >> 30 & 0x1ff], !unmap);
	if (level2 == NULL) {
		return unmap;
	}
	if (space->last_entry == &level2[address >> 21 & 0x1ff]) {
		level3 = space->last_table;             /* page after page of one buffer: the same table */
	} else {
		level3 = space_next(space, &level2[address >> 21 & 0x1ff], !unmap);
		space->last_entry = &level2[address >> 21 & 0x1ff];
		space->last_table = level3;
	}
	if (level3 == NULL) {
		space->last_entry = NULL;
		return unmap;
	}
	uint64_t *leaf = &level3[address >> 12 & 0x1ff];
	if (space == &adreno_core_space && (kll_mapping || (*leaf & KLL_INDEX) != 0)) {
		uint64_t old_entry = *leaf;
		if ((old_entry & PTE_PAGE) == PTE_PAGE && (old_entry & PTE_ADDRESS) != 0) {
			(void)kll_ref(old_entry & PTE_ADDRESS, (old_entry & KLL_INDEX) != 0, false);
		}
		if (!unmap && !kll_ref(phys, (attributes & KLL_INDEX) != 0, true)) {
			space->map_failure = "llc-ref";
			return false;
		}
		if (!unmap && (attributes & KLL_INDEX) != 0) {
			adreno_kll_pages++;
		}
	}
	*leaf = unmap ? 0 : phys | attributes | PTE_PAGE;
	space_changed(space, level3);
	return true;
}

bool
adreno_block_new(struct gpu_space *space, struct gpu_block *block, uint64_t address, uint32_t size, uint64_t attributes)
{
	block->address = address;
	block->size = (size + 4095) & ~4095u;
	if (kmem_alloc(kernel_map, &block->memory, round_page(block->size), KMA_KOBJECT | KMA_ZERO | KMA_DATA,
	    VM_KERN_MEMORY_IOKIT) != KERN_SUCCESS) {
		return false;
	}
	for (uint32_t offset = 0; offset < block->size; offset += 4096) {
		if (!adreno_space_map(space, address + offset, kvtophys(block->memory + offset), attributes)) {
			return false;
		}
	}
	adreno_to_memory(block->memory, block->size);
	step_say("%s sees %#llx..%#llx in memory of ours (%#llx)\n", space->name, address, address + block->size - 1,
	    kvtophys(block->memory));
	return true;
}

/*
 * A second view of a block without this processor's cache in between, for memory that both
 * sides write a word at a time. Only blocks of one page of ours: those are in one piece.
 */
vm_offset_t
adreno_block_uncached(const struct gpu_block *block)
{
	uint64_t phys = kvtophys(block->memory);

	for (uint32_t offset = 0; offset < block->size; offset += 4096) {
		if (kvtophys(block->memory + offset) != phys + offset) {
			return 0;
		}
	}
	return ml_io_map_wcomb(phys, block->size);
}

uint32_t
adreno_smmu_context(const struct gpu_space *space)
{
	return (smmu_pages + space->context) * smmu_page;
}

/* What a context has recorded of a request it could not serve. */
bool
adreno_space_faulted(const struct gpu_space *space)
{
	uint32_t context = adreno_smmu_context(space), status = rd(adreno_smmu.base + context + SMMU_CB_FSR);

	if ((status & SMMU_FSR_ALL) == 0) {             /* bits 10:9 only tell the format of the syndrome */
		return false;
	}
	step_say("THE SMMU REFUSED %s: status %#x, address %#llx, syndrome %#x\n", space->name, status,
	    (uint64_t)rd(adreno_smmu.base + context + SMMU_CB_FAR + 4) << 32 | rd(adreno_smmu.base + context + SMMU_CB_FAR),
	    rd(adreno_smmu.base + context + SMMU_CB_FSYNR0));
	return true;
}

/*
 * One more stream through a context that is on. A match is taken only as the device tree has
 * it, a stream and the mask 0x400: one entry for streams 0 and 1 (mask 0x401) reads back 0.
 */
bool
adreno_space_stream(struct gpu_space *space, uint32_t match, uint32_t stream)
{
	const uint32_t smask = (stream == 0 && adreno_is_a650()) ? 0x401u : SMMU_STREAM_MASK;

	put(&adreno_smmu, "s2cr", SMMU_S2CR(match), space->context);
	put(&adreno_smmu, "smr", SMMU_SMR(match), SMMU_SMR_VALID | smask << 16 | stream);
	if (get(&adreno_smmu, "smr", SMMU_SMR(match)) != (SMMU_SMR_VALID | smask << 16 | stream) ||
	    (get(&adreno_smmu, "s2cr", SMMU_S2CR(match)) & 0x300ff) != space->context) {
		step_say("the SMMU did not take what was written: stream %u is not going through context %u\n", stream,
		    space->context);
		return false;
	}
	return true;
}

/* Give a context our tables and send a stream through it; `match` is the entry of the stream table to use. */
bool
adreno_space_on(struct gpu_space *space, uint32_t match, uint32_t stream)
{
	uint32_t context = adreno_smmu_context(space);
	uint64_t root = space->tables[0].phys | (uint64_t)space->context << 48;        /* tagged with the context's number */

	for (uint32_t i = 0; i < space->table_count; i++) {
		adreno_to_memory((vm_offset_t)space->tables[i].table, 4096);
	}
	put(&adreno_smmu, "cb sctlr", context + SMMU_CB_SCTLR, 0);
	put(&adreno_smmu, "cba2r", smmu_page + SMMU_CBA2R(space->context), SMMU_CBA2R_64_BIT);
	put(&adreno_smmu, "cbar", smmu_page + SMMU_CBAR(space->context), SMMU_CBAR_STAGE_1);
	put(&adreno_smmu, "cb tcr2", context + SMMU_CB_TCR2, SMMU_TCR2);
	put(&adreno_smmu, "cb tcr", context + SMMU_CB_TCR, SMMU_TCR_39_BITS);
	put(&adreno_smmu, "cb ttbr0, low", context + SMMU_CB_TTBR0, (uint32_t)root);
	put(&adreno_smmu, "cb ttbr0, high", context + SMMU_CB_TTBR0 + 4, (uint32_t)(root >> 32));
	put(&adreno_smmu, "cb ttbr1, low", context + SMMU_CB_TTBR1, 0);
	put(&adreno_smmu, "cb ttbr1, high", context + SMMU_CB_TTBR1 + 4, 0);
	put(&adreno_smmu, "cb mair0", context + SMMU_CB_MAIR0, SMMU_MAIR0);
	put(&adreno_smmu, "cb mair1", context + SMMU_CB_MAIR1, !space->context && kll_mair ? KLL_NWA : 0);
	put(&adreno_smmu, "cb fsr", context + SMMU_CB_FSR, SMMU_FSR_ALL);
	put(&adreno_smmu, "cb tlbiasid", context + SMMU_CB_TLBIASID, space->context);
	put(&adreno_smmu, "cb tlbsync", context + SMMU_CB_TLBSYNC, 1);
	if (!wait_for(&adreno_smmu, context + SMMU_CB_TLBSTATUS, 1, 0, 100)) {
		step_say("the SMMU does not finish forgetting old translations (%#x)\n",
		    rd(adreno_smmu.base + context + SMMU_CB_TLBSTATUS));
		return false;
	}
	put(&adreno_smmu, "cb sctlr", context + SMMU_CB_SCTLR, SMMU_SCTLR_ON | space->control);
	const uint32_t smask = (stream == 0 && adreno_is_a650()) ? 0x401u : SMMU_STREAM_MASK;

	put(&adreno_smmu, "s2cr", SMMU_S2CR(match), space->context);
	put(&adreno_smmu, "smr", SMMU_SMR(match), SMMU_SMR_VALID | smask << 16 | stream);

	/* the global ones are the hypervisor's to grant: see what it made of them */
	if (get(&adreno_smmu, "smr", SMMU_SMR(match)) != (SMMU_SMR_VALID | smask << 16 | stream) ||
	    (get(&adreno_smmu, "s2cr", SMMU_S2CR(match)) & 0x300ff) != space->context ||
	    (get(&adreno_smmu, "cbar", smmu_page + SMMU_CBAR(space->context)) & 0x30000) != (SMMU_CBAR_STAGE_1 & 0x30000) ||
	    !(get(&adreno_smmu, "cb sctlr", context + SMMU_CB_SCTLR) & 1) ||
	    get(&adreno_smmu, "cb ttbr0, low", context + SMMU_CB_TTBR0) != (uint32_t)root ||
	    get(&adreno_smmu, "cb ttbr0, high", context + SMMU_CB_TTBR0 + 4) != (uint32_t)(root >> 32)) {
		step_say("the SMMU did not take what was written: stream %u is not going through context %u\n", stream,
		    space->context);
		return false;
	}
	get(&adreno_smmu, "cb tcr", context + SMMU_CB_TCR);
	get(&adreno_smmu, "cba2r", smmu_page + SMMU_CBA2R(space->context));
	get(&adreno_smmu, "cb tcr2", context + SMMU_CB_TCR2);
	get(&adreno_smmu, "cb fsr", context + SMMU_CB_FSR);
	get(&adreno_smmu, "sgfsr", SMMU_SGFSR);
	return true;
}

/* A stream goes nowhere again ... */
void
adreno_stream_off(uint32_t match)
{
	put(&adreno_smmu, "smr", SMMU_SMR(match), 0);
	put(&adreno_smmu, "s2cr", SMMU_S2CR(match), SMMU_S2CR_FAULT);
}

/* ... and its context translates nothing; what the SMMU refused it is said before. */
void
adreno_space_off(struct gpu_space *space, uint32_t match)
{
	adreno_space_faulted(space);
	adreno_stream_off(match);
	put(&adreno_smmu, "cb sctlr", adreno_smmu_context(space) + SMMU_CB_SCTLR, 0);
}

/*
 * Both without a word, for a kernel that is on its way back to the loader: the match is taken away and the stream sent to fault, not the
 * context switched off alone. One whose SCTLR is cleared is skipped, and what the core or the GMU still writes would go to the physical
 * memory its addresses name: somebody else's after the run.
 */
void
adreno_stream_cut(uint32_t match)
{
	wr(adreno_smmu.base + SMMU_SMR(match), 0);
	wr(adreno_smmu.base + SMMU_S2CR(match), SMMU_S2CR_FAULT);
}

void
adreno_space_cut(const struct gpu_space *space, uint32_t match)
{
	adreno_stream_cut(match);
	wr(adreno_smmu.base + adreno_smmu_context(space) + SMMU_CB_SCTLR, 0);
}

/* The same for the first COUNT of both, whoever left them: without spaces of ours at hand. */
void
adreno_smmu_off(uint32_t count)
{
	for (uint32_t match = 0; match < count; match++) {
		adreno_stream_off(match);
		put(&adreno_smmu, "cb sctlr", (smmu_pages + match) * smmu_page + SMMU_CB_SCTLR, 0);
	}
}

/* ---- SM8250 Kona LLCC probe, opt-in start, and safe restore ---- */

static void
kll_read(vm_offset_t base, struct kll_snapshot *s)
{
	for (unsigned i = 0; i < 2; i++) {
		s->control[i] = rd(base + KLL_ACT(11 + i));
		s->state[i] = rd(base + KLL_STATE(11 + i)) & 3u;
		s->a0[i] = rd(base + KLL_A0(11 + i));
		s->a1[i] = rd(base + KLL_A1(11 + i));
	}
	s->dis = rd(base + KLL_DIS);
	s->pcb = rd(base + KLL_PCB);
	s->wrsc = rd(base + KLL_WRSC);
}

static bool
kll_layout(void)
{
	const struct darwin_board *b = darwin_board();

	return b != NULL && b->soc != NULL && strcmp(b->soc, "sm8250") == 0 && adreno_is_a650() &&
	    adreno_gbif.phys == 0x03d0f000 && adreno_gbif.base != 0 &&
	    adreno_smmu.phys == 0x03da0000 && adreno_smmu.base != 0 && adreno_smmu.size == 0x10000 &&
	    smmu_page == 4096 && smmu_pages == 8 && adreno_is.core_on && adreno_is.core_space_on;
}

static bool
kll_map(void)
{
	if (kll_bank[0] == 0) {
		kll_bank[0] = ml_io_map(KLL_BANK(0), 0x31000);
	}
	if (kll_bc == 0) {
		kll_bc = ml_io_map(KLL_BCAST, 0x31000);
	}
	if (kll_bank[0] == 0 || kll_bc == 0) {
		return false;
	}
	uint32_t version = rd(kll_bc + KLL_VERSION);
	uint32_t count = rd(kll_bank[0] + KLL_STATUS) >> 28;
	printf("gpu-llc: hw=%#x banks=%u\n", version, count);
	if ((version >> 16) != 0x0200 || count != KLL_BANKS) {
		return false;
	}
	for (unsigned i = 1; i < KLL_BANKS; i++) {
		if (kll_bank[i] == 0) {
			kll_bank[i] = ml_io_map(KLL_BANK(i), 0x31000);
		}
		if (kll_bank[i] == 0 || (rd(kll_bank[i] + KLL_STATUS) >> 28) != count) {
			return false;
		}
	}
	return true;
}

static bool
kll_requested(void)
{
	uint32_t value = 0;

	if (!PE_parse_boot_argn("gpu_llc", &value, sizeof(value)) || value != 1) {
		return false;
	}
	if (PE_parse_boot_argn("gpu_llc_probe", &value, sizeof(value)) ||
	    (PE_parse_boot_argn("gpu_cached", &value, sizeof(value)) && value != 0) ||
	    (PE_parse_boot_argn("gpu_recover", &value, sizeof(value)) && value != 0) ||
	    (PE_parse_boot_argn("llcc", &value, sizeof(value)) && value != 0)) {
		printf("gpu-llc: conflicting arguments, off\n");
		return false;
	}
	return true;
}

void
adreno_kll_prepare(void)
{
	kll_mair = adreno_is_a650() && kll_requested();
}

void
adreno_kll_probe(void)
{
	uint32_t option = 0;

	if (!PE_parse_boot_argn("gpu_llc_probe", &option, sizeof(option)) || option != 1) {
		return;
	}
	if (!kll_layout() || !kll_map()) {
		printf("gpu-llc: read-only probe refused\n");
		return;
	}
	vm_offset_t cb = adreno_smmu.base + adreno_smmu_context(&adreno_core_space);
	uint32_t route = rd(adreno_gbif.base + GBIF_SCACHE_CNTL1);
	printf("gpu-llc: read-only gbif=%#x/%#x cb0 tcr=%#x mair=%#x/%#x\n",
	    rd(adreno_gbif.base + GBIF_SCACHE_CNTL0), route,
	    rd(cb + SMMU_CB_TCR), rd(cb + SMMU_CB_MAIR0), rd(cb + SMMU_CB_MAIR1));
	struct kll_snapshot first, s;
	bool stable = true, idle = true;
	kll_read(kll_bank[0], &first);
	for (unsigned i = 0; i < KLL_BANKS; i++) {
		kll_read(kll_bank[i], &s);
		printf("gpu-llc: bank=%u ctrl=%#x/%#x state=%u/%u a0=%#x/%#x a1=%#x/%#x dis=%#x pcb=%#x wrsc=%#x\n",
		    i, s.control[0], s.control[1], s.state[0], s.state[1], s.a0[0], s.a0[1], s.a1[0], s.a1[1],
		    s.dis, s.pcb, s.wrsc);
		idle &= s.state[0] == 2 && s.state[1] == 2 && !((s.control[0] | s.control[1]) & 1u);
		stable &= memcmp(&first, &s, sizeof(s)) == 0;
	}
	kll_read(kll_bank[0], &s);
	stable &= memcmp(&first, &s, sizeof(s)) == 0 && rd(adreno_gbif.base + GBIF_SCACHE_CNTL1) == route;
	printf("gpu-llc: read-only uniform=%u inactive=%u\n", stable, idle);
}

static bool
kll_uniform(const struct kll_snapshot *want)
{
	struct kll_snapshot have;

	for (unsigned i = 0; i < KLL_BANKS; i++) {
		kll_read(kll_bank[i], &have);
		if (memcmp(&have, want, sizeof(have)) != 0) {
			return false;
		}
	}
	return true;
}

static bool
kll_bits(uint32_t regno, uint32_t value)
{
	uint32_t old = rd(kll_bank[0] + regno);

	for (unsigned i = 1; i < KLL_BANKS; i++) {
		if (rd(kll_bank[i] + regno) != old) {
			return false;
		}
	}
	uint32_t next = (old & ~KLL_SLICES) | (value & KLL_SLICES);
	if (old != next) {
		wr(kll_bc + regno, next);
	}
	for (unsigned i = 0; i < KLL_BANKS; i++) {
		if (rd(kll_bank[i] + regno) != next) {
			return false;
		}
	}
	return true;
}

static bool
kll_dis_restore(void)
{
	if (!kll.dis_attempted) {
		return true;
	}
	const uint32_t saved = kll.saved.dis;
	bool repair = false;
	for (unsigned i = 0; i < KLL_BANKS; i++) {
		uint32_t now = rd(kll_bank[i] + KLL_DIS);
		if ((now ^ saved) & ~KLL_SLICES) {
			return false;
		}
		repair |= now != saved;
	}
	if (repair) {
		wr(kll_bc + KLL_DIS, saved);
	}
	for (unsigned i = 0; i < KLL_BANKS; i++) {
		if (rd(kll_bank[i] + KLL_DIS) != saved) {
			return false;
		}
	}
	kll.dis_attempted = false;
	printf("gpu-llc: capacity restored dis=%#x banks=4\n", saved);
	return true;
}

static bool
kll_slice(unsigned id, bool on)
{
	uint32_t op = on ? 2u : 4u;

	wr(kll_bc + KLL_ACT(id), op | 1u);
	wr(kll_bc + KLL_ACT(id), op);
	for (unsigned n = 0; n < 200; n++) {
		bool all = true;
		for (unsigned i = 0; i < KLL_BANKS; i++) {
			all &= (rd(kll_bank[i] + KLL_STATE(id)) & 3u) == (on ? 1u : 2u);
		}
		if (all) {
			return true;
		}
		spin_us(5);
	}
	printf("gpu-llc: slice=%u on=%u timed out\n", id, on);
	return false;
}

static void
kll_attrs(const struct kll_snapshot *values)
{
	for (unsigned i = 0; i < 2; i++) {
		wr(kll_bc + KLL_A1(11 + i), values->a1[i]);
		wr(kll_bc + KLL_A0(11 + i), values->a0[i]);
	}
}

bool
adreno_kll_stop(bool drained)
{
	if (!kll.changed || kll.poisoned) {
		return !kll.poisoned;
	}
	kll.online = kll_mapping = false;
	if (!drained) {
		goto fault;
	}
	if (kll.routed) {
		uint32_t now = rd(adreno_gbif.base + GBIF_SCACHE_CNTL1);
		if (now != kll.route && now != ((kll.route & ~KLL_ID_MASK) | KLL_IDS)) {
			goto fault;
		}
		if (now != kll.route) {
			wr(adreno_gbif.base + GBIF_SCACHE_CNTL1, kll.route);
		}
		if (rd(adreno_gbif.base + GBIF_SCACHE_CNTL1) != kll.route) {
			goto fault;
		}
		kll.routed = false;
	}
	while (kll.started > 0) {
		unsigned i = kll.started - 1;
		if (!kll_slice(11 + i, false)) {
			goto fault;
		}
		wr(kll_bc + KLL_ACT(11 + i), kll.saved.control[i]);
		kll.started--;
	}
	bool ok = kll_dis_restore();
	ok &= kll_bits(KLL_WRSC, kll.saved.wrsc);
	ok &= kll_bits(KLL_PCB, kll.saved.pcb);
	kll_attrs(&kll.saved);
	if (!ok) {
		goto fault;
	}
	for (unsigned i = 0; i < KLL_BANKS; i++) {
		struct kll_snapshot now, old = kll.saved;
		kll_read(kll_bank[i], &now);
		now.wrsc &= KLL_SLICES; now.pcb &= KLL_SLICES; now.dis &= KLL_SLICES;
		old.wrsc &= KLL_SLICES; old.pcb &= KLL_SLICES; old.dis &= KLL_SLICES;
		if (memcmp(&old, &now, sizeof(now)) != 0) {
			goto fault;
		}
	}
	kll.changed = false;
	printf("gpu-llc: restored=1 route=%#x inactive=2/2 pages=%llu\n", kll.route, (unsigned long long)adreno_kll_pages);
	return true;
fault:
	kll.poisoned = true;
	printf("gpu-llc: restored=0 drained=%u started=%u quarantine=1\n", drained, kll.started);
	return false;
}

void
adreno_kll_start(void)
{
	if (!kll_mair || kll.changed || kll.poisoned || kll_tlb_failed || !kll_layout() || !kll_map()) {
		return;
	}
	vm_offset_t cb = adreno_smmu.base + adreno_smmu_context(&adreno_core_space);
	if (!(rd(cb + SMMU_CB_SCTLR) & 1) || rd(cb + SMMU_CB_MAIR0) != SMMU_MAIR0 ||
	    rd(cb + SMMU_CB_MAIR1) != KLL_NWA || rd(cb + SMMU_CB_TCR) != SMMU_TCR_39_BITS) {
		return;
	}
	struct kll_snapshot *pre = &kll.saved;
	kll_read(kll_bank[0], pre);
	kll.route = rd(adreno_gbif.base + GBIF_SCACHE_CNTL1);
	if ((kll.route & KLL_ID_MASK) != 0 || !kll_uniform(pre)) {
		return;
	}
	if ((pre->dis & KLL_SLICES) != 0) {
		if (pre->dis != 0xffffffffu || (pre->pcb & KLL_SLICES) != KLL_SLICES ||
		    (pre->wrsc & KLL_SLICES) != KLL_SLICES) {
			return;
		}
		for (unsigned i = 0; i < 2; i++) {
			if (pre->control[i] != 0 || pre->a0[i] != 0 || pre->a1[i] != 0) {
				return;
			}
		}
	}
	struct kll_snapshot next = *pre;
	for (unsigned i = 0; i < 2; i++) {
		next.a0[i] = 0x0fff0000u;
		next.a1[i] = i ? 0x10000010u : 0x10000018u;
		if (pre->state[i] != 2 || (pre->control[i] != 0 && pre->control[i] != 4)) {
			return;
		}
		if ((pre->a0[i] != 0 || pre->a1[i] != 0) &&
		    (pre->a0[i] != next.a0[i] || pre->a1[i] != next.a1[i])) {
			return;
		}
	}
	next.dis &= ~KLL_SLICES;
	next.pcb |= KLL_SLICES;
	next.wrsc = (next.wrsc & ~KLL_SLICES) | (1u << 12);
	if (rd(adreno_gbif.base + GBIF_SCACHE_CNTL1) != kll.route || !kll_uniform(pre)) {
		return;
	}
	kll.changed = true;
	adreno_kll_pages = 0;
	kll_attrs(&next);
	if (!kll_bits(KLL_PCB, next.pcb) || !kll_bits(KLL_WRSC, next.wrsc)) {
		goto undo;
	}
	if (next.dis != pre->dis) {
		for (unsigned i = 0; i < KLL_BANKS; i++) {
			if (rd(kll_bank[i] + KLL_DIS) != pre->dis) {
				goto undo;
			}
		}
		kll.dis_attempted = true;
		wr(kll_bc + KLL_DIS, next.dis);
	}
	if (!kll_uniform(&next)) {
		goto undo;
	}
	if (kll.dis_attempted) {
		printf("gpu-llc: capacity dis=%#x->%#x pcb=%#x wrsc=%#x banks=4\n",
		    pre->dis, next.dis, next.pcb, next.wrsc);
	}
	for (unsigned i = 0; i < 2; i++) {
		kll.started = i + 1;
		if (!kll_slice(11 + i, true)) {
			goto undo;
		}
		next.state[i] = 1;
		next.control[i] = 2;
	}
	if (!kll_uniform(&next) || rd(adreno_gbif.base + GBIF_SCACHE_CNTL1) != kll.route) {
		goto undo;
	}
	kll.routed = true;
	wr(adreno_gbif.base + GBIF_SCACHE_CNTL1, kll.route | KLL_IDS);
	if (rd(adreno_gbif.base + GBIF_SCACHE_CNTL1) != (kll.route | KLL_IDS)) {
		goto undo;
	}
	kll.online = kll_mapping = true;
	printf("gpu-llc: active route=%#x->%#x banks=4\n", kll.route, kll.route | KLL_IDS);
	return;
undo:
	(void)adreno_kll_stop(true);
}
