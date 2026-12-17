/* LLJIT host: lljit_host module.ll O0|O2 tagged(0|1) name arg reps compile_reps
 * prints "result median_ms parse_us opt_us codegen_us cold_us peak_rss_mb" */
#include <llvm-c/Core.h>
#include <llvm-c/Error.h>
#include <llvm-c/IRReader.h>
#include <llvm-c/LLJIT.h>
#include <llvm-c/Orc.h>
#include <llvm-c/Target.h>
#include <llvm-c/TargetMachine.h>
#include <llvm-c/Transforms/PassBuilder.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
typedef int64_t I;
static double us(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e3; }
static void ck(LLVMErrorRef e) { if (e) { fprintf(stderr, "%s\n", LLVMGetErrorMessage(e)); exit(1); } }
static int cmp(const void *a, const void *b) { double d = *(double *)a - *(double *)b; return (d > 0) - (d < 0); }
static double med(double *v, int n) { qsort(v, n, sizeof *v, cmp); return v[n / 2]; }
int main(int c, char **v) {
  (void)c;
  int o2 = !strcmp(v[2], "O2"), tagged = atoi(v[3]), reps = atoi(v[6]), cr = atoi(v[7]);
  I arg = atoll(v[5]);
  double tp[64], to[64], tc[64], ms[64], t00 = us(), cold = 0;
  LLVMInitializeNativeTarget();
  LLVMInitializeNativeAsmPrinter();
  char *triple = LLVMGetDefaultTargetTriple(), *cpu = LLVMGetHostCPUName(), *feat = LLVMGetHostCPUFeatures(), *err = 0;
  LLVMTargetRef target;
  if (LLVMGetTargetFromTriple(triple, &target, &err)) return 1;
  LLVMCodeGenOptLevel lvl = o2 ? LLVMCodeGenLevelDefault : LLVMCodeGenLevelNone;
  LLVMTargetMachineRef tm = LLVMCreateTargetMachine(target, triple, cpu, feat, lvl, LLVMRelocPIC, LLVMCodeModelDefault);
  I (*fn)(I) = 0;
  for (int k = 0; k < cr; k++) {
    LLVMOrcLLJITBuilderRef b = LLVMOrcCreateLLJITBuilder();
    LLVMOrcLLJITBuilderSetJITTargetMachineBuilder(b, LLVMOrcJITTargetMachineBuilderCreateFromTargetMachine(
        LLVMCreateTargetMachine(target, triple, cpu, feat, lvl, LLVMRelocPIC, LLVMCodeModelDefault)));
    LLVMOrcLLJITRef j;
    ck(LLVMOrcCreateLLJIT(&j, b));
    LLVMOrcDefinitionGeneratorRef g;
    ck(LLVMOrcCreateDynamicLibrarySearchGeneratorForProcess(&g, LLVMOrcLLJITGetGlobalPrefix(j), 0, 0));
    LLVMOrcJITDylibAddGenerator(LLVMOrcLLJITGetMainJITDylib(j), g);
    double t0 = us();
    LLVMContextRef cx = LLVMContextCreate();
    LLVMMemoryBufferRef mb;
    if (LLVMCreateMemoryBufferWithContentsOfFile(v[1], &mb, &err)) { fprintf(stderr, "%s\n", err); return 1; }
    LLVMModuleRef m;
    if (LLVMParseIRInContext(cx, mb, &m, &err)) { fprintf(stderr, "%s\n", err); return 1; }
    LLVMSetTarget(m, triple);
    double t1 = us();
    if (o2) {
      LLVMPassBuilderOptionsRef po = LLVMCreatePassBuilderOptions();
      ck(LLVMRunPasses(m, "default<O2>", tm, po));
      LLVMDisposePassBuilderOptions(po);
    }
    double t2 = us();
    ck(LLVMOrcLLJITAddLLVMIRModule(j, LLVMOrcLLJITGetMainJITDylib(j), LLVMOrcCreateNewThreadSafeModule(m, LLVMOrcCreateNewThreadSafeContextFromLLVMContext(cx))));
    LLVMOrcExecutorAddress a;
    ck(LLVMOrcLLJITLookup(j, &a, v[4]));
    double t3 = us();
    fn = (I(*)(I))a;
    tp[k] = t1 - t0, to[k] = t2 - t1, tc[k] = t3 - t2;
    if (!k) cold = t3 - t00;
  }
  I r = 0;
  for (int k = 0; k < reps; k++) {
    double s = us();
    r = fn(tagged ? arg * 2 : arg);
    ms[k] = (us() - s) / 1e3;
  }
  struct rusage ru;
  getrusage(RUSAGE_SELF, &ru);
  printf("%lld %.4f %.1f %.1f %.1f %.1f %ld\n", (long long)(tagged ? r >> 1 : r), med(ms, reps), med(tp, cr), med(to, cr), med(tc, cr), cold, (long)ru.ru_maxrss >> 20);
}
