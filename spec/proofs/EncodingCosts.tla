---- MODULE EncodingCosts ----
EXTENDS Integers, TLAPS

\* Canonical signed LEB128 for a 32-bit word. One sign bit is
\* consumed in the last group. These lengths exclude the opcode.
Width(x) == IF (x+64>=0 /\ x<64) THEN 1
            ELSE IF (x+8192>=0 /\ x<8192) THEN 2
            ELSE IF (x+1048576>=0 /\ x<1048576) THEN 3
            ELSE IF (x+134217728>=0 /\ x<134217728) THEN 4
            ELSE 5
Expr(x,y) == 1+Width(x)+1+Width(y)+1
Folded(z) == 1+Width(z)

\* Independent of the binary operation, provided it produces the
\* correct i32 result. No section prefixes or subsequent rewrites.
THEOREM FoldGrowth ==
    ASSUME NEW x \in Int, NEW y \in Int, NEW z \in Int
    PROVE /\ Folded(z) <= Expr(x,y)+1
          /\ (Folded(z) > Expr(x,y) <=>
                /\ (x+64>=0 /\ x<64) /\ (y+64>=0 /\ y<64)
                /\ ~(z+134217728>=0 /\ z<134217728))
BY SMT DEF Expr, Folded, Width

THEOREM ShiftWitness ==
    /\ Expr(1,30)=5
    /\ Folded(1073741824)=6
BY SMT DEF Expr, Folded, Width

\* request_gc::plan_accesses. Count the helper and call sites. The
\* generic helper already exists. Its type and the new forwarding
\* signature are available with one-byte indices. Each load and store
\* site saves one literal, but takes a second call through the helper.
THEOREM FixedOffset ==
    ASSUME NEW sites \in Nat, NEW literal \in 2..6,
           NEW gets \in 2..3, sites>=12
    PROVE /\ 4*sites+4+2*gets+literal+2 < (4+literal)*sites
          /\ 3 < 2+gets+2
BY SMT

\* Reference slots in live arrays, excluding object headers, old
\* arrays during growth and allocator overhead.
THEOREM PageOccupancy ==
    ASSUME NEW pages \in Nat, NEW allocated \in Nat, allocated<=pages
    PROVE (pages+256*allocated <= 256*pages <=> 256*(pages-allocated)>=pages)
BY SMT
====
