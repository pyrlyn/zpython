// Spike: cost of raising and catching one exception through `depth` frames, with table-based unwinding and
// with an error value that every caller checks. Each frame owns one counted reference, as compiled Python would.
// clang++ -O2 exc.cpp -o exc && ./exc
#include <algorithm>
#include <chrono>
#include <cstdio>

static long live;
struct Ref {
    Ref() { live = live + 1; asm volatile("" ::: "memory"); }
    ~Ref() { live = live - 1; asm volatile("" ::: "memory"); }
};
struct Error { int code; };

__attribute__((noinline)) long unwinding(int depth, bool fail) {
    Ref r;
    if (depth == 0) { if (fail) throw Error{1}; return 1; }
    long v = unwinding(depth - 1, fail);
    asm volatile("" : "+r"(v));
    return v + 1;
}
constexpr long kError = -1;  // the runtime would keep the exception object in thread state
__attribute__((noinline)) long returning(int depth, bool fail) {
    Ref r;
    if (depth == 0) return fail ? kError : 1;
    long v = returning(depth - 1, fail);
    asm volatile("" : "+r"(v));
    if (__builtin_expect(v == kError, 0)) return kError;
    return v + 1;
}
template <class F> double ns(long n, F f) {
    double t[7];
    for (double &x : t) {
        auto a = std::chrono::steady_clock::now();
        for (long i = 0; i < n; i++) f();
        x = std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - a).count() / n;
    }
    std::sort(t, t + 7);
    return t[3];
}
int main() {
    volatile long sink = 0;
    printf("depth\traise_unwind_ns\traise_return_ns\tok_unwind_ns\tok_return_ns\n");
    for (int d : {1, 5, 20}) {
        double a = ns(100000, [&] { try { sink = unwinding(d, true); } catch (Error &e) { sink = e.code; } });
        double b = ns(2000000, [&] { sink = returning(d, true); });
        double c = ns(2000000, [&] { try { sink = unwinding(d, false); } catch (Error &e) { sink = e.code; } });
        double e = ns(2000000, [&] { sink = returning(d, false); });
        printf("%d\t%.1f\t%.1f\t%.1f\t%.1f\n", d, a, b, c, e);
    }
    if (live) { puts("reference leak"); return 1; }
}
