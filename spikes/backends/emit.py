"""Spike frontend: Python `ast` -> LLVM IR or zjit IR, for int/float scalar functions.

Throwaway research code. It has no objects, no exceptions and no bigints.

int models:
  raw      i64, wraps silently (not Python semantics)
  checked  i64, leaves the function through zpy_exit on overflow (the shape of a speculative guard)
  tagged   value << 1, low bit set = pointer to a bigint (mypyc's layout); slow paths are calls
  boxed    every int and float is a PyObject*, every operation calls the CPython C API (LLVM only)
"""
import ast
import struct
import sys

CMP = {ast.Lt: "lt", ast.LtE: "le", ast.Gt: "gt", ast.GtE: "ge", ast.Eq: "eq", ast.NotEq: "ne"}
OPS = {ast.Add: "add", ast.Sub: "sub", ast.Mult: "mul", ast.FloorDiv: "floordiv", ast.Mod: "mod", ast.Div: "div"}
LLOP = {"add": "add", "sub": "sub", "mul": "mul", "and": "and", "or": "or", "xor": "xor", "sar": "ashr", "shl": "shl", "sdiv": "sdiv", "srem": "srem"}
MAX, MIN = 2**63 - 1, -(2**63)


class Val:
    def __init__(self, reg, ty, const=None):
        self.reg, self.ty, self.const = reg, ty, const


class Llvm:
    """Text LLVM IR. Variables are allocas; SROA/mem2reg removes them."""

    def __init__(self):
        self.out, self.n, self.vars = [], 0, {}

    def t(self):
        self.n += 1
        return f"%t{self.n}"

    def begin(self, name, params):
        self.out.append(f"define i64 @{name}({', '.join(f'i64 %p{i}' for i in range(len(params)))}) #0 {{\nentry:")

    def param(self, i):
        return f"%p{i}"

    def end(self):
        self.out.append("}")

    def op(self, s):
        self.out.append("  " + s)

    def declare(self, var, ty):
        self.vars[var] = ty
        self.op(f"%{var} = alloca {self.ty(ty)}")

    def ty(self, ty):
        return "double" if ty == "float" else "i64"

    def get(self, var):
        r = self.t()
        self.op(f"{r} = load {self.ty(self.vars[var])}, ptr %{var}")
        return r

    def set(self, var, reg):
        self.op(f"store {self.ty(self.vars[var])} {reg}, ptr %{var}")

    def const(self, v):
        return str(v)

    def fconst(self, v):
        return "0x" + struct.pack(">d", v).hex().upper()

    def arith(self, op, a, b):
        r = self.t()
        self.op(f"{r} = {LLOP[op]} i64 {a}, {b}")
        return r

    def farith(self, op, a, b):
        r = self.t()
        self.op(f"{r} = f{op} double {a}, {b}")
        return r

    def itof(self, a):
        r = self.t()
        self.op(f"{r} = sitofp i64 {a} to double")
        return r

    def label(self, l):
        self.out.append(f"{l}:")

    def br(self, l):
        self.op(f"br label %{l}")

    def cbr(self, cond, a, b, yes, no, cold=None):
        r = self.t()
        c = cond if cond in ("eq", "ne") else ("s" + cond if cond[0] != "u" else cond)
        self.op(f"{r} = icmp {c} i64 {a}, {b}")
        self._br(r, yes, no, cold)

    def _br(self, r, yes, no, cold):
        prof = {None: "", yes: ", !prof !1", no: ", !prof !0"}[cold]
        self.op(f"br i1 {r}, label %{yes}, label %{no}{prof}")

    def fcbr(self, cond, a, b, yes, no):
        r = self.t()
        self.op(f"{r} = fcmp {'une' if cond == 'ne' else 'o' + cond} double {a}, {b}")
        self._br(r, yes, no, None)

    def overflow(self, op, a, b, bad, ok, consts):
        p, r, o = self.t(), self.t(), self.t()
        self.op(f"{p} = call {{i64, i1}} @llvm.s{op}.with.overflow.i64(i64 {a}, i64 {b})")
        self.op(f"{r} = extractvalue {{i64, i1}} {p}, 0")
        self.op(f"{o} = extractvalue {{i64, i1}} {p}, 1")
        self._br(o, bad, ok, bad)
        return r

    def call(self, name, args):
        r = self.t()
        self.op(f"{r} = call i64 @{name}({', '.join('i64 ' + a for a in args)})")
        return r

    def ret(self, a):
        self.op(f"ret i64 {a}")


class Zjit(Llvm):
    """zjit text IR. Variables are mutable vregs. `{{name}}` is a call target the host fills in."""

    def t(self):
        self.n += 1
        return f"v{self.n - 1}"

    def begin(self, name, params):
        self.out.append(f"func {name} {len(params)}\nentry:")
        self.n = len(params)

    def param(self, i):
        return f"v{i}"

    def end(self):
        pass

    def declare(self, var, ty):
        self.vars[var] = self.t()
        z = "fconst.f64 0.0" if ty == "float" else "const 0"
        self.op(f"{self.vars[var]} = {z}")

    def get(self, var):
        return self.vars[var]

    def set(self, var, reg):
        self.op(f"{self.vars[var]} = copy {reg}")

    def const(self, v):
        r = self.t()
        self.op(f"{r} = const {v}")
        return r

    def fconst(self, v):
        r = self.t()
        self.op(f"{r} = fconst.f64 {v!r}")
        return r

    def arith(self, op, a, b):
        r = self.t()
        self.op(f"{r} = {op} {a} {b}")
        return r

    def farith(self, op, a, b):
        r = self.t()
        self.op(f"{r} = {op}.f64 {a} {b}")
        return r

    def itof(self, a):
        r = self.t()
        self.op(f"{r} = cvt.f64.i64 {a}")
        return r

    def br(self, l):
        self.op(f"br {l}")

    def cbr(self, cond, a, b, yes, no, cold=None):
        self.op(f"cbr {cond} {a} {b} {yes} {no}")

    def fcbr(self, cond, a, b, yes, no):
        r = self.t()
        self.op(f"{r} = fcmp.f64 {cond} {a} {b}")
        self.cbr("ne", r, self.const(0), yes, no)

    def overflow(self, op, a, b, bad, ok, consts):
        # zjit IR has no overflow flag and no high half of a multiply: spell the check out.
        if op == "mul":
            return self.mul_overflow(a, b, bad, ok, consts)
        r = self.arith(op, a, b)
        x, y = (self.arith("xor", a, r), self.arith("xor", b, r)) if op == "add" else (self.arith("xor", a, b), self.arith("xor", a, r))
        self.cbr("lt", self.arith("and", x, y), self.const(0), bad, ok)
        return r

    def mul_overflow(self, a, b, bad, ok, consts):
        ca, cb = consts
        r = self.arith("mul", a, b)
        if ca is None and cb is None:
            # Conservative: both operands must fit i32, anything else takes the slow path.
            lim, span = self.const(2**31), self.const(2**32)
            mid = f"mulhi{self.n}"
            self.cbr("uge", self.arith("add", a, lim), span, bad, mid)
            self.label(mid)
            self.cbr("uge", self.arith("add", b, lim), span, bad, ok)
            return r
        c, x = (ca, b) if ca is not None else (cb, a)
        assert c > 0
        lim = MAX // c
        self.cbr("ugt", self.arith("add", x, self.const(lim)), self.const(2 * lim), bad, ok)
        return r

    def call(self, name, args):
        r = self.t()
        self.op(f"{r} = call {{{{{name}}}}} {' '.join(args)}")
        return r

    def ret(self, a):
        self.op(f"ret {a}")


class Fn:
    def __init__(self, node, be, model):
        self.node, self.b, self.model, self.l, self.dead = node, be, model, 0, False
        self.types = {}

    def label(self, hint):
        self.l += 1
        return f"{hint}_{self.l}"

    # ---- type inference: just enough for the kernels
    def typeof(self, e):
        match e:
            case ast.Constant():
                return type(e.value).__name__
            case ast.Name():
                return self.types[e.id]
            case ast.BinOp():
                return "float" if isinstance(e.op, ast.Div) or "float" in (self.typeof(e.left), self.typeof(e.right)) else "int"
            case ast.Call():
                return "float" if e.func.id == "float" else "int"
        raise NotImplementedError(ast.dump(e))

    def infer(self):
        for a in self.node.args.args:
            self.types[a.arg] = a.annotation.id
        for s in ast.walk(self.node):
            if isinstance(s, ast.Assign) and isinstance(s.targets[0], ast.Name):
                self.types.setdefault(s.targets[0].id, self.typeof(s.value))

    def run(self):
        params = [a.arg for a in self.node.args.args]
        self.infer()
        self.b.begin(self.node.name, params)
        for v, ty in self.types.items():
            self.b.declare(v, "int" if self.model == "boxed" else ty)
        if self.model == "boxed":
            for v in self.types:
                self.b.set(v, "0")
        # Merge slots of slow paths live in the entry block so that SROA can promote them.
        self.slots = sum(1 for n in ast.walk(self.node) if isinstance(n, (ast.BinOp, ast.AugAssign)))
        self.slot = 0
        if self.model == "tagged":
            for i in range(self.slots):
                self.b.declare(f"slow{i}", "int")
        for i, p in enumerate(params):
            self.b.set(p, self.b.param(i))
        self.body(self.node.body)
        if self.model == "checked":
            self.b.label("overflow_exit")
            self.b.ret(self.b.call("zpy_exit", [self.b.const(0)]))
        self.b.end()

    def body(self, stmts):
        for s in stmts:
            self.stmt(s)
            if self.dead:
                return

    def assign(self, name, v):
        if self.model == "boxed":
            old = self.b.get(name)
            self.b.set(name, v.reg)
            self.b.call("zpy_decref", [old])
        else:
            self.b.set(name, v.reg)

    def stmt(self, s):
        b = self.b
        match s:
            case ast.Expr(value=ast.Constant()):
                pass
            case ast.Assign(targets=[ast.Name(id=n)]):
                self.assign(n, self.expr(s.value))
            case ast.Assign(targets=[ast.Tuple(elts=ts)]):
                vals = [self.expr(e) for e in s.value.elts]
                if isinstance(b, Zjit):
                    for v in vals:
                        r = b.t()
                        b.op(f"{r} = copy {v.reg}")
                        v.reg = r
                for t, v in zip(ts, vals):
                    self.assign(t.id, v)
            case ast.AugAssign():
                self.assign(s.target.id, self.expr(ast.BinOp(ast.Name(s.target.id), s.op, s.value)))
            case ast.Return():
                v = self.expr(s.value)
                if self.model == "boxed":
                    for n in self.types:
                        b.call("zpy_decref", [b.get(n)])
                b.ret(v.reg)
                self.dead = True
            case ast.While():
                head, body, end = self.label("head"), self.label("body"), self.label("end")
                b.br(head)
                b.label(head)
                self.cond(s.test, body, end)
                b.label(body)
                self.body(s.body)
                if not self.dead:
                    b.br(head)
                self.dead = False
                b.label(end)
            case ast.If():
                yes, no, end = self.label("then"), self.label("else"), self.label("fi")
                self.cond(s.test, yes, no if s.orelse else end)
                alive = False
                for lab, body in ((yes, s.body), (no, s.orelse)):
                    if body:
                        b.label(lab)
                        self.body(body)
                        if not self.dead:
                            b.br(end)
                            alive = True
                        self.dead = False
                assert alive or not s.orelse
                b.label(end)
            case _:
                raise NotImplementedError(ast.dump(s))

    def cond(self, e, yes, no):
        b = self.b
        if isinstance(e, ast.BoolOp):
            assert isinstance(e.op, ast.And)
            for x in e.values[:-1]:
                nxt = self.label("and")
                self.cond(x, nxt, no)
                b.label(nxt)
            return self.cond(e.values[-1], yes, no)
        l, r, c = self.expr(e.left), self.expr(e.comparators[0]), CMP[type(e.ops[0])]
        if self.model == "boxed":
            code = ["lt", "le", "eq", "ne", "gt", "ge"].index(c)  # Py_LT .. Py_GE
            return b.cbr("ne", b.call("zpy_cmp", [l.reg, r.reg, b.const(code)]), b.const(0), yes, no)
        if l.ty == "float":
            return b.fcbr(c, l.reg, r.reg, yes, no)
        if self.model == "tagged":
            slow = self.tag_check([l, r])
            if slow:
                fast = self.label("cmpfast")
                b.cbr("ne", slow, b.const(0), self.slowcmp(l, r, c, yes, no, fast), fast, cold=self.last)
                self.flush()
                b.label(fast)
        b.cbr(c, l.reg, r.reg, yes, no)

    def slowcmp(self, l, r, c, yes, no, fast):
        lab = self.last = self.label("cmpslow")

        def emit():
            b = self.b
            b.label(lab)
            code = ["lt", "le", "eq", "ne", "gt", "ge"].index(c)
            b.cbr("ne", b.call("zpy_tag_cmp", [l.reg, r.reg, b.const(code)]), b.const(0), yes, no)

        self.pending = emit
        return lab

    def flush(self):
        self.pending()

    def tag_check(self, vals):
        regs = [v.reg for v in vals if v.const is None]
        if not regs:
            return None
        x = regs[0] if len(regs) == 1 else self.b.arith("or", *regs)
        return self.b.arith("and", x, self.b.const(1))

    def expr(self, e):
        b = self.b
        match e:
            case ast.Constant(value=float(v)):
                if self.model == "boxed":
                    bits = struct.unpack("<q", struct.pack("<d", v))[0]
                    return Val(b.call("zpy_fconst", [b.const(bits)]), "float")
                return Val(b.fconst(v), "float", v)
            case ast.Constant(value=v):
                if self.model == "boxed":
                    return Val(b.call("zpy_const", [b.const(v)]), "int")
                return Val(b.const(v * 2 if self.model == "tagged" else v), "int", v)
            case ast.Name():
                r = b.get(e.id)
                if self.model == "boxed":
                    b.call("zpy_incref", [r])
                return Val(r, self.types[e.id])
            case ast.Call(func=ast.Name(id="float")):
                v = self.expr(e.args[0])
                if self.model == "boxed":
                    return Val(b.call("zpy_float", [v.reg]), "float")
                # The spike converts small ints only; a tagged bigint would need a slow path here too.
                return Val(b.itof(b.arith("sar", v.reg, b.const(1)) if self.model == "tagged" else v.reg), "float")
            case ast.Call():
                return Val(b.call(e.func.id, [self.expr(a).reg for a in e.args]), "int")
            case ast.BinOp():
                l, r, op = self.expr(e.left), self.expr(e.right), OPS[type(e.op)]
                if self.model == "boxed":
                    return Val(b.call("zpy_" + op, [l.reg, r.reg]), self.typeof(e))
                if l.ty == "float":
                    return Val(b.farith(op, l.reg, r.reg), "float")
                return Val(self.int_op(op, l, r), "int")
        raise NotImplementedError(ast.dump(e))

    def int_op(self, op, l, r):
        b, model = self.b, self.model
        div = op in ("floordiv", "mod")
        if model == "raw" and not div:
            return b.arith(op, l.reg, r.reg)
        if model == "tagged":
            bad = self.label("slow")
        elif model == "checked":
            bad = "overflow_exit"
        # Guards
        if model == "tagged":
            t = self.tag_check([l, r])
            if t:
                ok = self.label("small")
                b.cbr("ne", t, b.const(0), bad, ok, cold=bad)
                b.label(ok)
        if div:
            # Zero and -1 divisors. A nonzero constant divisor needs no check.
            if r.const is None:
                if model == "raw":  # no check at all: division by zero is undefined
                    return self.divmod(op, l.reg, r.reg)
                ok = self.label("nz")
                b.cbr("eq", r.reg, b.const(0), bad, ok, cold=bad)
                b.label(ok)
                ok2 = self.label("nm1")
                b.cbr("eq", r.reg, b.const(-2 if model == "tagged" else -1), bad, ok2, cold=bad)
                b.label(ok2)
            res = self.divmod(op, l.reg, r.reg)
            if op == "floordiv" and model == "tagged":
                res = b.arith("shl", res, b.const(1))
        else:
            ok = self.label("ok")
            lr, consts = l.reg, (l.const, r.const)
            rr = r.reg
            if op == "mul" and model == "tagged":  # untag exactly one side
                if l.const is not None:
                    lr = b.const(l.const)
                else:
                    rr = b.const(r.const) if r.const is not None else b.arith("sar", rr, b.const(1))
            res = b.overflow(op, lr, rr, bad, ok, consts)
            b.label(ok)
        if model != "tagged":
            return res
        slot = f"slow{self.slot}"
        self.slot += 1
        join = self.label("join")
        b.set(slot, res)
        b.br(join)
        b.label(bad)
        b.set(slot, b.call("zpy_tag_" + op, [l.reg, r.reg]))
        b.br(join)
        b.label(join)
        return b.get(slot)

    def divmod(self, op, x, y):
        """Python's floor division and modulo from the truncating hardware division, branch-free."""
        b = self.b
        q = b.arith("sdiv", x, y)
        rem = b.arith("sub", x, b.arith("mul", q, y))
        signs = b.arith("sar", b.arith("xor", rem, y), b.const(63))
        nonzero = b.arith("sar", b.arith("or", rem, b.arith("sub", b.const(0), rem)), b.const(63))
        fix = b.arith("and", signs, nonzero)
        return b.arith("add", q, fix) if op == "floordiv" else b.arith("add", rem, b.arith("and", y, fix))


HELPERS1 = ["zpy_exit", "zpy_incref", "zpy_decref", "zpy_const", "zpy_fconst", "zpy_float"]
HELPERS2 = ["zpy_" + t + o for t in ("", "tag_") for o in ("add", "sub", "mul", "floordiv", "mod", "div")]
HELPERS3 = ["zpy_cmp", "zpy_tag_cmp"]


def compile_module(src, backend, model):
    """Returns {function: ir text} for zjit, one module text for LLVM."""
    fns = {}
    for node in ast.parse(src).body:
        if isinstance(node, ast.FunctionDef):
            be = Zjit() if backend == "zjit" else Llvm()
            Fn(node, be, model).run()
            fns[node.name] = "\n".join(be.out) + "\n"
    if backend == "zjit":
        return fns
    text = [f"declare {{i64, i1}} @llvm.s{o}.with.overflow.i64(i64, i64)" for o in ("add", "sub", "mul")]
    for n, hs in ((1, HELPERS1), (2, HELPERS2), (3, HELPERS3)):
        text += [f"declare i64 @{h}({', '.join(['i64'] * n)})" for h in hs]
    text += fns.values()
    text += ["attributes #0 = { nounwind }", '!0 = !{!"branch_weights", i32 2000, i32 1}', '!1 = !{!"branch_weights", i32 1, i32 2000}']
    return "\n".join(text) + "\n"


if __name__ == "__main__":
    # usage: emit.py llvm|zjit raw|checked|tagged|boxed < kernels.py
    out = compile_module(sys.stdin.read(), sys.argv[1], sys.argv[2])
    print(out if isinstance(out, str) else "\n".join(out.values()))
