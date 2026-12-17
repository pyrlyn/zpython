/* Slow-path helpers for the spike. Tagged helpers handle results that fit 63 bits and abort on
 * a real bigint; boxed helpers call the CPython C API and consume their argument references. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
typedef int64_t I;
#define X __attribute__((visibility("default"), used, noinline))
long long zpy_slow_count;
X I zpy_exit(I x) { (void)x; zpy_slow_count++; return -1; }
static I bigint(void) { fprintf(stderr, "bigint needed\n"); exit(42); }
static I tag(__int128 v) { zpy_slow_count++; return v >= -((__int128)1 << 62) && v < ((__int128)1 << 62) ? (I)v * 2 : bigint(); }
#define U(a) ((a) & 1 ? bigint() : (a) >> 1)
X I zpy_tag_add(I a, I b) { return tag((__int128)U(a) + U(b)); }
X I zpy_tag_sub(I a, I b) { return tag((__int128)U(a) - U(b)); }
X I zpy_tag_mul(I a, I b) { return tag((__int128)U(a) * U(b)); }
X I zpy_tag_floordiv(I a, I b) { (void)a; (void)b; return bigint(); }
X I zpy_tag_mod(I a, I b) { (void)a; (void)b; return bigint(); }
X I zpy_tag_div(I a, I b) { (void)a; (void)b; return bigint(); }
X I zpy_tag_cmp(I a, I b, I c) { (void)a; (void)b; (void)c; return bigint(); }
#ifdef BOXED
#include <Python.h>
#define O(x) ((PyObject *)(x))
static I ck(PyObject *r) { if (!r) { PyErr_Print(); exit(1); } return (I)r; }
X I zpy_incref(I a) { Py_XINCREF(O(a)); return 0; }
X I zpy_decref(I a) { Py_XDECREF(O(a)); return 0; }
static struct { I key; PyObject *v; } ints[256], flts[256];
X I zpy_const(I v) { unsigned h = (unsigned)v & 255; if (!ints[h].v || ints[h].key != v) { ints[h].key = v; ints[h].v = PyLong_FromLongLong(v); } return (I)Py_NewRef(ints[h].v); }
X I zpy_fconst(I v) { unsigned h = (unsigned)((uint64_t)v >> 48) * 31 & 255; if (!flts[h].v || flts[h].key != v) { union { I i; double d; } u = {v}; flts[h].key = v; flts[h].v = PyFloat_FromDouble(u.d); } return (I)Py_NewRef(flts[h].v); }
#define BIN(n, f) X I zpy_##n(I a, I b) { I r = ck(f(O(a), O(b))); Py_DECREF(O(a)); Py_DECREF(O(b)); return r; }
BIN(add, PyNumber_Add) BIN(sub, PyNumber_Subtract) BIN(mul, PyNumber_Multiply)
BIN(floordiv, PyNumber_FloorDivide) BIN(mod, PyNumber_Remainder) BIN(div, PyNumber_TrueDivide)
X I zpy_float(I a) { I r = ck(PyNumber_Float(O(a))); Py_DECREF(O(a)); return r; }
X I zpy_cmp(I a, I b, I c) { static const int m[] = {Py_LT, Py_LE, Py_EQ, Py_NE, Py_GT, Py_GE}; int r = PyObject_RichCompareBool(O(a), O(b), m[c]); Py_DECREF(O(a)); Py_DECREF(O(b)); return r; }
I box(I v) { if (!Py_IsInitialized()) Py_Initialize(); return (I)PyLong_FromLongLong(v); }
I unbox(I v) { return PyLong_AsLongLong(O(v)); }
#else
#define N(n) X I zpy_##n(I a, I b) { (void)a; (void)b; return bigint(); }
N(incref) N(decref) N(const) N(fconst) N(float) N(add) N(sub) N(mul) N(floordiv) N(mod) N(div)
X I zpy_cmp(I a, I b, I c) { (void)a; (void)b; (void)c; return bigint(); }
#endif
