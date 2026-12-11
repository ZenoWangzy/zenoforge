---- MODULE RevertHold_TTrace_1797009122 ----
EXTENDS RevertHold, Sequences, TLCExt, Toolbox, Naturals, TLC

_expression ==
    LET RevertHold_TEExpression == INSTANCE RevertHold_TEExpression
    IN RevertHold_TEExpression!expression
----

_trace ==
    LET RevertHold_TETrace == INSTANCE RevertHold_TETrace
    IN RevertHold_TETrace!trace
----

_prop ==
    ~<>[](
        decided = (1)
        /\
        stopFile = (FALSE)
        /\
        pr = (FALSE)
        /\
        prAfterStop = (FALSE)
        /\
        claims = (1)
        /\
        main = ("red")
        /\
        prUnderHold = (FALSE)
        /\
        redSha = (1)
        /\
        hold = ("expired")
    )
----

_init ==
    /\ decided = _TETrace[1].decided
    /\ stopFile = _TETrace[1].stopFile
    /\ prUnderHold = _TETrace[1].prUnderHold
    /\ redSha = _TETrace[1].redSha
    /\ pr = _TETrace[1].pr
    /\ main = _TETrace[1].main
    /\ hold = _TETrace[1].hold
    /\ prAfterStop = _TETrace[1].prAfterStop
    /\ claims = _TETrace[1].claims
----

_next ==
    /\ \E i,j \in DOMAIN _TETrace:
        /\ \/ /\ j = i + 1
              /\ i = TLCGet("level")
        /\ decided  = _TETrace[i].decided
        /\ decided' = _TETrace[j].decided
        /\ stopFile  = _TETrace[i].stopFile
        /\ stopFile' = _TETrace[j].stopFile
        /\ prUnderHold  = _TETrace[i].prUnderHold
        /\ prUnderHold' = _TETrace[j].prUnderHold
        /\ redSha  = _TETrace[i].redSha
        /\ redSha' = _TETrace[j].redSha
        /\ pr  = _TETrace[i].pr
        /\ pr' = _TETrace[j].pr
        /\ main  = _TETrace[i].main
        /\ main' = _TETrace[j].main
        /\ hold  = _TETrace[i].hold
        /\ hold' = _TETrace[j].hold
        /\ prAfterStop  = _TETrace[i].prAfterStop
        /\ prAfterStop' = _TETrace[j].prAfterStop
        /\ claims  = _TETrace[i].claims
        /\ claims' = _TETrace[j].claims

\* Uncomment the ASSUME below to write the states of the error trace
\* to the given file in Json format. Note that you can pass any tuple
\* to `JsonSerialize`. For example, a sub-sequence of _TETrace.
    \* ASSUME
    \*     LET J == INSTANCE Json
    \*         IN J!JsonSerialize("RevertHold_TTrace_1797009122.json", _TETrace)

=============================================================================

 Note that you can extract this module `RevertHold_TEExpression`
  to a dedicated file to reuse `expression` (the module in the 
  dedicated `RevertHold_TEExpression.tla` file takes precedence 
  over the module `RevertHold_TEExpression` below).

---- MODULE RevertHold_TEExpression ----
EXTENDS RevertHold, Sequences, TLCExt, Toolbox, Naturals, TLC

expression == 
    [
        \* To hide variables of the `RevertHold` spec from the error trace,
        \* remove the variables below.  The trace will be written in the order
        \* of the fields of this record.
        decided |-> decided
        ,stopFile |-> stopFile
        ,prUnderHold |-> prUnderHold
        ,redSha |-> redSha
        ,pr |-> pr
        ,main |-> main
        ,hold |-> hold
        ,prAfterStop |-> prAfterStop
        ,claims |-> claims
        
        \* Put additional constant-, state-, and action-level expressions here:
        \* ,_stateNumber |-> _TEPosition
        \* ,_decidedUnchanged |-> decided = decided'
        
        \* Format the `decided` variable as Json value.
        \* ,_decidedJson |->
        \*     LET J == INSTANCE Json
        \*     IN J!ToJson(decided)
        
        \* Lastly, you may build expressions over arbitrary sets of states by
        \* leveraging the _TETrace operator.  For example, this is how to
        \* count the number of times a spec variable changed up to the current
        \* state in the trace.
        \* ,_decidedModCount |->
        \*     LET F[s \in DOMAIN _TETrace] ==
        \*         IF s = 1 THEN 0
        \*         ELSE IF _TETrace[s].decided # _TETrace[s-1].decided
        \*             THEN 1 + F[s-1] ELSE F[s-1]
        \*     IN F[_TEPosition - 1]
    ]

=============================================================================



Parsing and semantic processing can take forever if the trace below is long.
 In this case, it is advised to uncomment the module below to deserialize the
 trace from a generated binary file.

\*
\*---- MODULE RevertHold_TETrace ----
\*EXTENDS RevertHold, IOUtils, TLC
\*
\*trace == IODeserialize("RevertHold_TTrace_1797009122.bin", TRUE)
\*
\*=============================================================================
\*

---- MODULE RevertHold_TETrace ----
EXTENDS RevertHold, TLC

trace == 
    <<
    ([decided |-> 0,stopFile |-> FALSE,pr |-> FALSE,prAfterStop |-> FALSE,claims |-> 0,main |-> "red",prUnderHold |-> FALSE,redSha |-> 1,hold |-> "none"]),
    ([decided |-> 0,stopFile |-> FALSE,pr |-> FALSE,prAfterStop |-> FALSE,claims |-> 1,main |-> "red",prUnderHold |-> FALSE,redSha |-> 1,hold |-> "fresh"]),
    ([decided |-> 1,stopFile |-> FALSE,pr |-> FALSE,prAfterStop |-> FALSE,claims |-> 1,main |-> "red",prUnderHold |-> FALSE,redSha |-> 1,hold |-> "fresh"]),
    ([decided |-> 1,stopFile |-> FALSE,pr |-> FALSE,prAfterStop |-> FALSE,claims |-> 1,main |-> "red",prUnderHold |-> FALSE,redSha |-> 1,hold |-> "expired"])
    >>
----


=============================================================================

---- CONFIG RevertHold_TTrace_1797009122 ----
CONSTANTS
    MaxSha = 2
    MaxClaims = 1
    DecideOnHold = TRUE
    IgnoreHold = FALSE
    IgnoreStop = FALSE
    AllowStop = FALSE

PROPERTY
    _prop

CHECK_DEADLOCK
    \* CHECK_DEADLOCK off because of PROPERTY or INVARIANT above.
    FALSE

INIT
    _init

NEXT
    _next

CONSTANT
    _TETrace <- _trace

ALIAS
    _expression
=============================================================================
\* Generated on Fri Dec 11 09:12:06 PST 2026