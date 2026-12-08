------------------------- MODULE HoldsAndUnlistedHosts -------------------------
(***************************************************************************)
(* Upfront protocol model for Wave 2: `allow-hold-or-deny`,                *)
(* `held-requests-and-asks` and `limited-ask-unlisted-hosts`.              *)
(*                                                                         *)
(* One limited computer with "ask on unlisted hosts" switched on. The      *)
(* engine (core and store) issues numbered rule versions and keeps the     *)
(* computer's one open ask, a line per request fingerprint (host, body     *)
(* hash), and your answers. The helper (the boundary and Ravine's          *)
(* resolver) decides each lookup and each request with the rule version    *)
(* it holds, parks held requests, applies your answers and asks the        *)
(* upstream DNS server. The guest is hostile: it looks names up, chooses   *)
(* bodies, reuses its client request id across bodies and gives up while   *)
(* a request is held or waits for its address. Every message between       *)
(* engine, helper and upstream resolver is explicit; crashes, dropped      *)
(* connections, failed lookups and Ravine's two timers are actions. Only   *)
(* the engine's and the helper's own steps are fair.                       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Hosts,           \* hosts the guest can name
  Bodies,          \* body hashes; every copy carries the same client request id
  ListedAtStart,   \* hosts on the computer's allowlist in version 1
  NSlots,          \* requests the guest sends in one behaviour
  MaxV,            \* rule versions the core may issue (1 = the computer's first rules)
  MaxFaults,       \* crashes and message losses in one behaviour
  \* Rules of the protocol. All TRUE in the passing run; one set FALSE plants a fault.
  UpstreamAfterYes,  \* an unlisted name is resolved upstream only after Allow once or Allow & add
  RecheckAtRelease,  \* a released or resolved request is decided again by the helper's rules
  MatchBody,         \* a yes matches host and body hash (FALSE: host and client request id)
  AnswerFence,       \* an answer is applied only once the helper holds its rule version
  DurableSpent       \* the helper's list of spent answers survives its crash

Kinds   == {"allow", "hold", "deny"}
Unl     == "*"                                    \* the rule "hold a request to an unlisted host"
AskRule == [k |-> "hold", h |-> Unl]
Rules   == [k : Kinds, h : Hosts] \cup {AskRule}
R1      == {[k |-> "allow", h |-> h] : h \in ListedAtStart} \cup {AskRule}
Slots   == 1..NSlots
Gens    == 1..NSlots
Answers == {"once", "add", "deny", "always"}
Final   == {"fwd", "denied", "ended"}

Has(R, k, h) == [k |-> k, h |-> h] \in R
Listed(R, h) == Has(R, "allow", h) /\ ~Has(R, "deny", h)

\* deny > hold > allow > no rule (deny). Rules are a set: no order exists to matter.
Decide(R, h) ==
  CASE Has(R, "deny", h)                                       -> "deny"
    [] Has(R, "hold", h) \/ (AskRule \in R /\ ~Has(R, "allow", h)) -> "hold"
    [] Has(R, "allow", h)                                      -> "allow"
    [] OTHER                                                   -> "none"

\* The specification of which-rule-wins, rule by rule: a rule matches a host, and the strictest
\* verdict among the matching rules wins. Checked for every set of rules over every host.
Rank(a)       == CASE a = "deny" -> 3 [] a = "hold" -> 2 [] a = "allow" -> 1 [] OTHER -> 0
Matches(r, R, h) == IF r.h = Unl THEN ~Has(R, "allow", h) ELSE r.h = h
Verdicts(R, h)   == {r.k : r \in {x \in R : Matches(x, R, h)}}
Strictest(R, h)  == IF Verdicts(R, h) = {} THEN "none"
                    ELSE CHOOSE a \in Verdicts(R, h) : \A c \in Verdicts(R, h) : Rank(c) <= Rank(a)
ASSUME StrictestWinsOrderFree == \A R \in SUBSET Rules, h \in Hosts : Decide(R, h) = Strictest(R, h)

MatchB(x, y) == IF MatchBody THEN x = y ELSE TRUE

\* The exact-body race is checked on the unlisted hosts; a listed host gets one body, to keep the run small.
SendBodies(h) == IF h \in ListedAtStart THEN {CHOOSE b \in Bodies : TRUE} ELSE Bodies
FPs           == UNION {{<<h, b>> : b \in SendBodies(h)} : h \in Hosts}
\* The rule you add outside an ask: deny an unlisted host.
EditRules == {[k |-> "deny", h |-> h] : h \in Hosts \ ListedAtStart}

VARIABLES
  slot,      \* [Slots -> request]: what the boundary did with each request
  sent,      \* requests the guest has sent
  gdns,      \* [Hosts -> lookup]: the address the guest holds for each name
  hv,        \* rule version the helper applies (kept in its lease)
  hTok,      \* late yeses (Allow once) the helper holds for the next exact copy
  hSpent,    \* answers the helper has spent, written before it forwards
  hres,      \* [Hosts -> none|pending|real]: the helper's upstream resolution of each name
  upq,       \* lookups in flight to the upstream DNS server: [h, v, why, and the yes (b, g) behind it]
  cv,        \* newest rule version the core issued
  issued,    \* [1..MaxV -> rules]: the rules issued at each version
  ent,       \* [FPs -> line]: the open ask's line for each fingerprint, and its answer
  approved,  \* ghost: every Allow once or Allow & add you gave, as (host, body, line generation)
  toH, toE,  \* messages in flight on the engine-helper connection, each way
  link,      \* up | down: the engine-helper connection; it loses messages only by dropping
  faults,    \* crashes and losses so far
  cut        \* ghost, read only while no fault happened: a hold ended early (limit passed, or guest gave up)

guestV  == <<sent, gdns>>
helperV == <<hv, hTok, hSpent, hres, upq>>
engineV == <<cv, issued, ent, approved>>
metaV   == <<faults, cut, link>>
vars    == <<slot, guestV, helperV, engineV, toH, toE, metaV>>

Blank      == [st |-> "free", h |-> "-", b |-> "-", hd |-> 0, how |-> "-", yb |-> "-", g |-> 0, va |-> 0]
Ended      == [Blank EXCEPT !.st = "ended"]
DenyRec(w) == [Blank EXCEPT !.st = "denied", !.how = w]
ParkRec(h, b) == [Blank EXCEPT !.st = "parked", !.h = h, !.b = b]
\* hd: the helper's version when it forwarded. yb, g, va: the yes it used (its body, ask line, version).
FwdRec(h, b, how, yb, g, va) ==
  [st |-> "fwd", h |-> h, b |-> b, hd |-> hv, how |-> how, yb |-> yb, g |-> g, va |-> va]
ResRec(h, b, how, yb, g, va) ==
  [st |-> "resolving", h |-> h, b |-> b, hd |-> 0, how |-> how, yb |-> yb, g |-> g, va |-> va]
\* A request passes: forwarded at once when the helper holds the host's real address, otherwise it
\* waits for the upstream answer.
PassRec(h, b, how, yb, g, va) ==
  IF hres[h] = "real" THEN FwdRec(h, b, how, yb, g, va) ELSE ResRec(h, b, how, yb, g, va)

Parked(s)    == slot[s].st \in {"parked", "late"}
\* A request released or allowed, waiting for the upstream address of its host ("rlate": Ravine's
\* limit on that wait has passed).
Resolving(s) == slot[s].st \in {"resolving", "rlate"}
Waiting      == {"parked", "late", "resolving", "rlate"}

Msg(t, h, b, g, a, v) == [t |-> t, h |-> h, b |-> b, g |-> g, a |-> a, v |-> v]
RulesMsg(v)       == Msg("rules", "-", "-", 0, "-", v)
AskMsg(h, b)      == Msg("ask", h, b, 0, "-", hv)
DoneMsg(h, b, g)  == Msg("done", h, b, g, "-", 0)
AnsMsg(fp)        == Msg("ans", fp[1], fp[2], ent[fp].g, ent[fp].a, ent[fp].va)
Key(h, b, g)      == [h |-> h, b |-> b, g |-> g]

\* A message is written to the connection only while it is up; otherwise the reconnect resends it.
SendH(ms) == IF link = "up" THEN toH \cup ms ELSE toH
SendE(ms) == IF link = "up" THEN toE \cup ms ELSE toE

\* Ask Ravine's upstream resolver for h, unless an answer is held or already asked for.
Query(h, why, b, g) ==
  IF hres[h] # "none"
  THEN UNCHANGED <<hres, upq>>
  ELSE /\ hres' = [hres EXCEPT ![h] = "pending"]
       /\ upq' = upq \cup {[h |-> h, v |-> hv, why |-> why, b |-> b, g |-> g]}

\* Spend a yes as it forwards: written to the spent list, then confirmed to the engine.
SpendIf(cond, k) ==
  IF cond
  THEN /\ hSpent' = hSpent \cup {k}
       /\ toE' = SendE({DoneMsg(k.h, k.b, k.g)})
  ELSE UNCHANGED <<hSpent, toE>>

\* Requests that wait for an address end without being forwarded. Each unspent yes they carry is
\* kept: back to the late yeses for the next exact copy, or spent if its host is listed now, since
\* the rule then lets that copy through. Only a deny at release uses a yes up without forwarding.
KeepYeses(S) ==
  LET Y    == {slot[s] : s \in {x \in S : slot[x].how = "yes"}}
      Done == {r \in Y : Listed(issued[hv], r.h)}
      Back == Y \ Done
  IN /\ hSpent' = hSpent \cup {Key(r.h, r.yb, r.g) : r \in Done}
     /\ toE' = SendE({DoneMsg(r.h, r.yb, r.g) : r \in Done})
     /\ hTok' = hTok \cup {[h |-> r.h, b |-> r.yb, g |-> r.g, va |-> r.va] : r \in Back}

TypeOK ==
  /\ slot \in [Slots -> [st : {"free", "parked", "late", "resolving", "rlate", "fwd", "denied", "ended"},
                          h : Hosts \cup {"-"}, b : Bodies \cup {"-"}, hd : 0..MaxV,
                          how : {"-", "rule", "yes", "you"}, yb : Bodies \cup {"-"},
                          g : 0..NSlots, va : 0..MaxV]]
  /\ sent \in 0..NSlots
  /\ gdns \in [Hosts -> {"none", "waiting", "fake", "real", "refused"}]
  /\ hv \in 1..MaxV /\ cv \in 1..MaxV /\ hv <= cv
  /\ hTok \subseteq [h : Hosts, b : Bodies, g : Gens, va : 1..MaxV]
  /\ hSpent \subseteq [h : Hosts, b : Bodies, g : Gens]
  /\ hres \in [Hosts -> {"none", "pending", "real"}]
  /\ upq \subseteq [h : Hosts, v : 1..MaxV, why : {"lookup", "rule", "yes"},
                    b : Bodies \cup {"-"}, g : 0..NSlots]
  /\ issued \in [1..MaxV -> SUBSET Rules]
  /\ approved \subseteq [h : Hosts, b : Bodies, g : Gens]
  /\ ent \in [FPs -> [a : {"none", "open"} \cup Answers, g : 0..NSlots, va : 0..MaxV, done : BOOLEAN]]
  /\ toH \subseteq [t : {"rules", "ans"}, h : Hosts \cup {"-"}, b : Bodies \cup {"-"},
                    g : 0..NSlots, a : Answers \cup {"-"}, v : 0..MaxV]
  /\ toE \subseteq [t : {"ask", "done"}, h : Hosts, b : Bodies, g : 0..NSlots, a : {"-"}, v : 0..MaxV]
  /\ faults \in 0..MaxFaults /\ cut \in BOOLEAN /\ link \in {"up", "down"}

Init ==
  /\ slot = [s \in Slots |-> Blank]
  /\ sent = 0
  \* The guest already looked up its listed hosts, and the helper holds their real addresses.
  /\ gdns = [h \in Hosts |-> IF h \in ListedAtStart THEN "real" ELSE "none"]
  /\ hv = 1 /\ hTok = {} /\ hSpent = {}
  /\ hres = [h \in Hosts |-> IF h \in ListedAtStart THEN "real" ELSE "none"] /\ upq = {}
  /\ cv = 1
  /\ issued = [v \in 1..MaxV |-> IF v = 1 THEN R1 ELSE {}]
  /\ ent = [fp \in FPs |-> [a |-> "none", g |-> 0, va |-> 0, done |-> FALSE]]
  /\ approved = {}
  /\ toH = {} /\ toE = {}
  /\ faults = 0 /\ cut = FALSE /\ link = "up"

-----------------------------------------------------------------------------
(* The guest, and the helper's first answer to it. A lookup or a request    *)
(* reaching the boundary and the helper's decision are one step: the        *)
(* boundary is the helper.                                                  *)

\* Ravine's resolver answers a lookup. A denied name is refused; a listed name is resolved upstream;
\* an unlisted name gets a local placeholder address mapped to it, and nothing goes upstream.
GuestLookup(h) ==
  /\ gdns[h] \in {"none", "refused"}
  /\ LET R == issued[hv] IN
     CASE Has(R, "deny", h) ->
            /\ gdns' = [gdns EXCEPT ![h] = "refused"]
            /\ UNCHANGED <<hres, upq>>
       [] Listed(R, h) ->
            IF hres[h] = "real"
            THEN /\ gdns' = [gdns EXCEPT ![h] = "real"]
                 /\ UNCHANGED <<hres, upq>>
            ELSE /\ gdns' = [gdns EXCEPT ![h] = "waiting"]
                 /\ Query(h, "rule", "-", 0)
       [] AskRule \in R ->
            /\ gdns' = [gdns EXCEPT ![h] = "fake"]
            /\ IF UpstreamAfterYes THEN UNCHANGED <<hres, upq>> ELSE Query(h, "lookup", "-", 0)
       [] OTHER ->
            /\ gdns' = [gdns EXCEPT ![h] = "refused"]
            /\ UNCHANGED <<hres, upq>>
  /\ UNCHANGED <<slot, sent, hv, hTok, hSpent, engineV, toH, toE, metaV>>

\* The guest connects to the address it holds (a placeholder maps back to its name) and sends a
\* request with a body of its choosing.
GuestSend(h, b) ==
  /\ sent < NSlots
  /\ gdns[h] \in {"fake", "real"}
  /\ sent' = sent + 1
  /\ LET s    == sent + 1
         d    == Decide(issued[hv], h)
         toks == {t \in hTok : t.h = h /\ MatchB(t.b, b)}
     IN CASE d = "deny" ->              \* refused at once, no ask; a late yes it matches is used up
               /\ slot' = [slot EXCEPT ![s] = DenyRec("rule")]
               /\ hTok' = hTok \ toks
               /\ hSpent' = hSpent \cup {Key(t.h, t.b, t.g) : t \in toks}
               /\ toE' = SendE({DoneMsg(t.h, t.b, t.g) : t \in toks})
               /\ UNCHANGED <<hres, upq>>
          [] d \in {"hold", "none"} /\ toks # {} ->   \* a late yes lets this copy pass, once
               \E t \in toks :
                 /\ slot' = [slot EXCEPT ![s] = PassRec(h, b, "yes", t.b, t.g, t.va)]
                 /\ hTok' = hTok \ {t}
                 /\ SpendIf(hres[h] = "real", Key(t.h, t.b, t.g))
                 /\ Query(h, "yes", t.b, t.g)
          [] d = "hold" ->              \* parked; the request joins the computer's open ask
               /\ slot' = [slot EXCEPT ![s] = ParkRec(h, b)]
               /\ toE' = SendE({AskMsg(h, b)})
               /\ UNCHANGED <<hTok, hSpent, hres, upq>>
          [] d = "allow" ->
               /\ slot' = [slot EXCEPT ![s] = PassRec(h, b, "rule", "-", 0, 0)]
               /\ Query(h, "rule", "-", 0)
               /\ UNCHANGED <<hTok, hSpent, toE>>
          [] OTHER ->                   \* no rule: denied
               /\ slot' = [slot EXCEPT ![s] = DenyRec("rule")]
               /\ UNCHANGED <<hTok, hSpent, hres, upq, toE>>
  /\ UNCHANGED <<gdns, hv, engineV, toH, metaV>>

\* The program inside gives up, or its connection closes, while the request is held or waits for its
\* address. A yes it carried is kept.
GuestCancel(s) ==
  /\ slot[s].st \in Waiting
  /\ slot' = [slot EXCEPT ![s] = Ended]
  /\ KeepYeses({s})
  /\ cut' = (faults = 0)
  /\ UNCHANGED <<guestV, hv, hres, upq, engineV, toH, faults, link>>

-----------------------------------------------------------------------------
(* The helper.                                                              *)

\* Ravine's hold limit passes. Time is not forced: what must follow is that the helper ends the hold.
TimerFires(s) ==
  /\ slot[s].st = "parked"
  /\ slot' = [slot EXCEPT ![s].st = "late"]
  /\ cut' = (faults = 0)
  /\ UNCHANGED <<guestV, helperV, engineV, toH, toE, faults, link>>

\* The helper ends the hold itself: refused as held and not answered. The ask stays open.
HoldLimit(s) ==
  /\ slot[s].st = "late"
  /\ slot' = [slot EXCEPT ![s] = Ended]
  /\ UNCHANGED <<guestV, helperV, engineV, toH, toE, metaV>>

\* Ravine's limit on the wait for an upstream address passes. Not forced, like the hold limit.
ResolveTimerFires(s) ==
  /\ slot[s].st = "resolving"
  /\ slot' = [slot EXCEPT ![s].st = "rlate"]
  /\ cut' = (faults = 0)
  /\ UNCHANGED <<guestV, helperV, engineV, toH, toE, faults, link>>

\* The helper ends the wait itself: the request is refused, and a yes it carried is kept.
ResolveLimit(s) ==
  /\ slot[s].st = "rlate"
  /\ slot' = [slot EXCEPT ![s] = Ended]
  /\ KeepYeses({s})
  /\ UNCHANGED <<guestV, hv, hres, upq, engineV, toH, metaV>>

\* A newer version only; a held request a deny rule now matches is refused.
HRecvRules(m) ==
  /\ m \in toH /\ m.t = "rules"
  /\ toH' = toH \ {m}
  /\ IF m.v > hv
     THEN /\ hv' = m.v
          /\ slot' = [s \in Slots |->
                        IF Parked(s) /\ Has(issued[m.v], "deny", slot[s].h)
                        THEN DenyRec("rule") ELSE slot[s]]
     ELSE UNCHANGED <<hv, slot>>
  /\ UNCHANGED <<guestV, hTok, hSpent, hres, upq, engineV, toE, metaV>>

\* An answer waits on the connection until the helper holds the rule version it was given under.
HRecvAns(m) ==
  /\ m \in toH /\ m.t = "ans"
  /\ AnswerFence => m.v <= hv
  /\ toH' = toH \ {m}
  /\ LET k      == Key(m.h, m.b, m.g)
         inprog == \/ \E t \in hTok : t.h = m.h /\ t.b = m.b /\ t.g = m.g
                   \/ \E s \in Slots : /\ Resolving(s) /\ slot[s].how = "yes"
                                       /\ slot[s].h = m.h /\ slot[s].yb = m.b /\ slot[s].g = m.g
         M      == {s \in Slots : Parked(s) /\ slot[s].h = m.h /\ MatchB(m.b, slot[s].b)}
         ack    == toE \cup {DoneMsg(m.h, m.b, m.g)}
     IN CASE k \in hSpent ->
               /\ toE' = ack
               /\ UNCHANGED <<slot, hTok, hSpent, hres, upq>>
          [] inprog ->
               UNCHANGED <<slot, hTok, hSpent, hres, upq, toE>>
          [] m.a \in {"deny", "always"} ->  \* this attempt is refused
               /\ slot' = [s \in Slots |-> IF s \in M THEN DenyRec("you") ELSE slot[s]]
               /\ hSpent' = hSpent \cup {k}
               /\ toE' = ack
               /\ UNCHANGED <<hTok, hres, upq>>
          [] M = {} /\ m.a = "once" ->  \* the hold already ended: the yes waits for the next copy
               /\ hTok' = hTok \cup {[h |-> m.h, b |-> m.b, g |-> m.g, va |-> m.v]}
               /\ UNCHANGED <<slot, hSpent, hres, upq, toE>>
          [] M = {} ->                  \* Allow & add: the host is listed now; a retry passes by the rule
               /\ hSpent' = hSpent \cup {k}
               /\ toE' = ack
               /\ UNCHANGED <<slot, hTok, hres, upq>>
          [] RecheckAtRelease /\ Decide(issued[hv], m.h) = "deny" ->  \* the yes is used up
               /\ slot' = [s \in Slots |-> IF s \in M THEN DenyRec("rule") ELSE slot[s]]
               /\ hSpent' = hSpent \cup {k}
               /\ toE' = ack
               /\ UNCHANGED <<hTok, hres, upq>>
          [] OTHER ->                   \* one copy passes; the others parked with it end
               \E x \in M :
                 /\ slot' = [s \in Slots |->
                               IF s = x THEN PassRec(slot[x].h, slot[x].b, "yes", m.b, m.g, m.v)
                               ELSE IF s \in M THEN Ended ELSE slot[s]]
                 /\ SpendIf(hres[m.h] = "real", k)
                 /\ Query(m.h, "yes", m.b, m.g)
                 /\ UNCHANGED hTok
  /\ UNCHANGED <<guestV, hv, engineV, metaV>>

\* The upstream DNS server answers a lookup Ravine sent it.
UpstreamReply(q) ==
  /\ q \in upq
  /\ upq' = upq \ {q}
  /\ hres' = [hres EXCEPT ![q.h] = "real"]
  /\ gdns' = [gdns EXCEPT ![q.h] = IF @ = "waiting" THEN "real" ELSE @]
  /\ UNCHANGED <<slot, sent, hv, hTok, hSpent, engineV, toH, toE, metaV>>

\* The upstream lookup fails or is lost: the name has no address. Every request waiting for it is
\* refused and keeps its yes; a lookup the guest made fails. An outside failure, counted as a fault.
UpstreamFail(q) ==
  /\ faults < MaxFaults /\ q \in upq
  /\ faults' = faults + 1
  /\ cut' = FALSE
  /\ upq' = upq \ {q}
  /\ hres' = [hres EXCEPT ![q.h] = "none"]
  /\ gdns' = [gdns EXCEPT ![q.h] = IF @ = "waiting" THEN "none" ELSE @]
  /\ LET S == {s \in Slots : Resolving(s) /\ slot[s].h = q.h}
     IN /\ slot' = [s \in Slots |-> IF s \in S THEN Ended ELSE slot[s]]
        /\ KeepYeses(S)
  /\ UNCHANGED <<sent, hv, engineV, toH, link>>

\* A request that waited for its real address is decided again and forwarded, spending its yes.
ForwardResolved(s) ==
  /\ Resolving(s)
  /\ hres[slot[s].h] = "real"
  /\ LET r == slot[s]
         k == Key(r.h, r.yb, r.g)
     IN /\ slot' = [slot EXCEPT ![s] =
                      IF RecheckAtRelease /\ Decide(issued[hv], r.h) = "deny"
                      THEN DenyRec("rule") ELSE FwdRec(r.h, r.b, r.how, r.yb, r.g, r.va)]
        /\ SpendIf(r.how = "yes", k)
  /\ UNCHANGED <<guestV, hv, hTok, hres, upq, engineV, toH, metaV>>

\* The helper crashes and is started again. Its connections close, so every hold ends and nothing
\* in flight either way arrives. Its lease (rule version, placeholder map) and spent list survive.
HCrash ==
  /\ faults < MaxFaults
  /\ faults' = faults + 1
  /\ slot' = [s \in Slots |-> IF slot[s].st \in Waiting THEN Ended ELSE slot[s]]
  /\ gdns' = [h \in Hosts |-> IF gdns[h] = "waiting" THEN "none" ELSE gdns[h]]
  /\ hTok' = {}
  /\ hSpent' = IF DurableSpent THEN hSpent ELSE {}
  /\ hres' = [h \in Hosts |-> "none"]
  /\ upq' = {}
  /\ toH' = {} /\ toE' = {} /\ link' = "down"
  /\ UNCHANGED <<sent, hv, engineV>>
  /\ cut' = FALSE

-----------------------------------------------------------------------------
(* The engine.                                                              *)

\* A held request opens a line of the computer's one open ask, or joins the line of its fingerprint.
ERecvAsk(m) ==
  /\ m \in toE /\ m.t = "ask"
  /\ toE' = toE \ {m}
  /\ LET fp == <<m.h, m.b>>
         e  == ent[fp]
     IN IF (e.a = "none" \/ (e.a \in Answers /\ e.done)) /\ e.g < NSlots
        THEN ent' = [ent EXCEPT ![fp] = [a |-> "open", g |-> e.g + 1, va |-> 0, done |-> FALSE]]
        ELSE UNCHANGED ent
  /\ UNCHANGED <<slot, guestV, helperV, cv, issued, approved, toH, metaV>>

ERecvDone(m) ==
  /\ m \in toE /\ m.t = "done"
  /\ toE' = toE \ {m}
  /\ ent' = IF ent[<<m.h, m.b>>].g = m.g
            THEN [ent EXCEPT ![<<m.h, m.b>>].done = TRUE] ELSE ent
  /\ UNCHANGED <<slot, guestV, helperV, cv, issued, approved, toH, metaV>>

\* The engine crashes and starts again: its connections drop; rules and asks are in its store.
ECrash ==
  /\ faults < MaxFaults
  /\ faults' = faults + 1
  /\ toH' = {} /\ toE' = {} /\ link' = "down"
  /\ UNCHANGED <<slot, guestV, helperV, engineV>>
  /\ cut' = FALSE

\* The connection between engine and helper drops: every message in flight either way is lost.
LinkDrop ==
  /\ faults < MaxFaults /\ link = "up"
  /\ faults' = faults + 1
  /\ toH' = {} /\ toE' = {} /\ link' = "down"
  /\ UNCHANGED <<slot, guestV, helperV, engineV>>
  /\ cut' = FALSE

\* The connection comes back. The engine sends its newest version and every answer the helper has not
\* confirmed; the helper raises again the ask of every request it still holds.
Reconnect ==
  /\ link = "down"
  /\ link' = "up"
  /\ toH' = {RulesMsg(cv)} \cup {AnsMsg(fp) : fp \in {f \in FPs : ent[f].a \in Answers /\ ~ent[f].done}}
  /\ toE' = {AskMsg(slot[s].h, slot[s].b) : s \in {x \in Slots : Parked(x)}}
  /\ UNCHANGED <<slot, guestV, helperV, engineV, faults, cut>>

\* Nothing is in flight and nothing waits at the helper: the run may stay where it is.
Settled ==
  /\ link = "up" /\ toH = {} /\ toE = {} /\ upq = {}
  /\ \A s \in Slots : slot[s].st \notin Waiting
  /\ UNCHANGED vars


-----------------------------------------------------------------------------
(* You, in the app.                                                         *)

\* The core issues rules R as version cv + 1.
NewVersion(R) ==
  /\ cv < MaxV
  /\ cv' = cv + 1
  /\ issued' = [issued EXCEPT ![cv + 1] = R]

\* Answer a line under the version in force; Allow & add and Always deny issue a new version first.
Answer(fp, a, va) ==
  /\ ent' = [ent EXCEPT ![fp] = [@ EXCEPT !.a = a, !.va = va]]
  /\ approved' = IF a \in {"once", "add"}
                 THEN approved \cup {Key(fp[1], fp[2], ent[fp].g)} ELSE approved
  /\ toH' = SendH({Msg("ans", fp[1], fp[2], ent[fp].g, a, va)}
                     \cup (IF va > cv THEN {RulesMsg(va)} ELSE {}))

\* Allow once: this exact request passes once; the allowlist is unchanged.
OwnerAllowOnce(fp) ==
  /\ ent[fp].a = "open"
  /\ Answer(fp, "once", cv)
  /\ UNCHANGED <<slot, guestV, helperV, cv, issued, toE, metaV>>

\* Allow & add: the host joins this computer's allowlist at the next version.
OwnerAllowAdd(fp) ==
  /\ ent[fp].a = "open"
  /\ ~Has(issued[cv], "allow", fp[1])
  /\ NewVersion(issued[cv] \cup {[k |-> "allow", h |-> fp[1]]})
  /\ Answer(fp, "add", cv + 1)
  /\ UNCHANGED <<slot, guestV, helperV, toE, metaV>>

\* Deny: this attempt is refused; no rule is added.
OwnerDeny(fp) ==
  /\ ent[fp].a = "open"
  /\ Answer(fp, "deny", cv)
  /\ UNCHANGED <<slot, guestV, helperV, cv, issued, toE, metaV>>

\* Always deny: a deny rule for the host at the next version.
OwnerAlwaysDeny(fp) ==
  /\ ent[fp].a = "open"
  /\ ~Has(issued[cv], "deny", fp[1])
  /\ NewVersion(issued[cv] \cup {[k |-> "deny", h |-> fp[1]]})
  /\ Answer(fp, "always", cv + 1)
  /\ UNCHANGED <<slot, guestV, helperV, toE, metaV>>

\* You add a rule outside any ask.
OwnerAddRule(r) ==
  /\ r \notin issued[cv]
  /\ NewVersion(issued[cv] \cup {r})
  /\ toH' = SendH({RulesMsg(cv + 1)})
  /\ UNCHANGED <<slot, guestV, helperV, ent, approved, toE, metaV>>

-----------------------------------------------------------------------------
(* The next-state relation. An action over a constant set is reported by  *)
(* TLC under its own name; one over a variable set is wrapped in a named    *)
(* operator so that it is too.                                              *)

HRecvRulesAny    == \E m \in toH : HRecvRules(m)
HRecvAnsAny      == \E m \in toH : HRecvAns(m)
UpstreamReplyAny == \E q \in upq : UpstreamReply(q)
UpstreamFailAny  == \E q \in upq : UpstreamFail(q)
ERecvAskAny      == \E m \in toE : ERecvAsk(m)
ERecvDoneAny     == \E m \in toE : ERecvDone(m)

Next ==
  \/ \E h \in Hosts : GuestLookup(h)
  \/ \E h \in Hosts : \E b \in SendBodies(h) : GuestSend(h, b)
  \/ \E s \in Slots : GuestCancel(s)
  \/ \E s \in Slots : TimerFires(s)
  \/ \E s \in Slots : HoldLimit(s)
  \/ \E s \in Slots : ResolveTimerFires(s)
  \/ \E s \in Slots : ResolveLimit(s)
  \/ HRecvRulesAny \/ HRecvAnsAny \/ UpstreamReplyAny \/ UpstreamFailAny
  \/ \E s \in Slots : ForwardResolved(s)
  \/ HCrash
  \/ ERecvAskAny \/ ERecvDoneAny \/ ECrash \/ LinkDrop \/ Reconnect
  \/ \E fp \in FPs : OwnerAllowOnce(fp)
  \/ \E fp \in FPs : OwnerAllowAdd(fp)
  \/ \E fp \in FPs : OwnerDeny(fp)
  \/ \E fp \in FPs : OwnerAlwaysDeny(fp)
  \/ \E r \in EditRules : OwnerAddRule(r)
  \/ Settled

HRecvAnsFor(fp)     == \E m \in toH : m.t = "ans" /\ m.h = fp[1] /\ m.b = fp[2] /\ HRecvAns(m)
UpstreamReplyFor(h) == \E q \in upq : q.h = h /\ UpstreamReply(q)

\* Weak fairness on the engine's and the helper's own steps only. The guest, you, the clock, the
\* upstream DNS server and faults are never forced.
Fairness ==
  /\ WF_vars(HRecvRulesAny)
  /\ \A fp \in FPs : WF_vars(HRecvAnsFor(fp))
  /\ \A s \in Slots : WF_vars(HoldLimit(s)) /\ WF_vars(ResolveLimit(s)) /\ WF_vars(ForwardResolved(s))
  /\ WF_vars(ERecvAskAny) /\ WF_vars(ERecvDoneAny) /\ WF_vars(Reconnect)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Safety.                                                                  *)

Fwd(s) == slot[s].st = "fwd"

\* An unlisted name goes upstream only for a request you allowed (once, or by adding its host).
NoUnlistedUpstreamDns ==
  \A q \in upq :
    \/ Listed(issued[q.v], q.h)
    \/ q.why = "yes" /\ Key(q.h, q.b, q.g) \in approved

\* No request is forwarded while a deny rule the helper enforces matches its host.
DenyAlwaysWins == \A s \in Slots : Fwd(s) => ~Has(issued[slot[s].hd], "deny", slot[s].h)

\* A yes forwards only the exact body its ask line showed.
ApprovalBindsExactBody ==
  \A s \in Slots : (Fwd(s) /\ slot[s].how = "yes") => slot[s].yb = slot[s].b

\* An answer forwards at most one request.
YesSpentOnce ==
  \A fp \in FPs, g \in Gens :
    Cardinality({s \in Slots : /\ Fwd(s) /\ slot[s].how = "yes"
                               /\ slot[s].h = fp[1] /\ slot[s].yb = fp[2] /\ slot[s].g = g}) <= 1

\* A yes is applied under rules at least as new as those you gave it under.
AnswerVersionFence == \A s \in Slots : (Fwd(s) /\ slot[s].how = "yes") => slot[s].hd >= slot[s].va

\* A denied host is never looked up upstream and never opens an ask.
AlwaysDenyNoUpstream ==
  /\ \A q \in upq : ~Has(issued[q.v], "deny", q.h)
  /\ \A m \in toE : m.t = "ask" => ~Has(issued[m.v], "deny", m.h)

-----------------------------------------------------------------------------
(* Liveness.                                                                *)

\* Once Ravine's hold limit has passed, the request stops being held (refused, or released by a yes
\* that came first); once the limit on a wait for an upstream address has passed, that wait ends.
EveryHoldEnds ==
  \A s \in Slots :
    /\ (slot[s].st = "late") ~> ~Parked(s)
    /\ (slot[s].st = "rlate") ~> (slot[s].st \in Final)

\* The helper ends on the newest rules.
RulesConverge == <>[](hv = cv)

\* An Allow once is never lost: it is spent, the helper keeps it for the next copy, or a request
\* carrying it waits for its address (and gives it back if that wait ends without forwarding).
YesNeverLost ==
  \A fp \in FPs, g \in Gens :
    (ent[fp].a = "once" /\ ent[fp].g = g)
      ~> [](\/ Key(fp[1], fp[2], g) \in hSpent
            \/ \E t \in hTok : t.h = fp[1] /\ t.b = fp[2] /\ t.g = g
            \/ \E s \in Slots : /\ Resolving(s) /\ slot[s].how = "yes"
                              /\ slot[s].h = fp[1] /\ slot[s].yb = fp[2] /\ slot[s].g = g)

\* No-fault progress: when the upstream server answers, with no fault, no wait cut short and no deny
\* rule, a held request you answer Allow & add or Allow once is resolved upstream and forwarded.
UpstreamAnswers == \A h \in Hosts : WF_vars(UpstreamReplyFor(h))

PassesOn(fp, a) ==
  (ent[fp].a = a /\ \E s \in Slots : Parked(s) /\ slot[s].h = fp[1] /\ slot[s].b = fp[2])
    ~> (\E s \in Slots : Fwd(s) /\ slot[s].h = fp[1] /\ slot[s].b = fp[2] /\ hres[fp[1]] = "real")

\* Rules only grow, but for the ask rule, so a deny rule ever issued is in the newest version.
DenyIssued == \E h \in Hosts : Has(issued[cv], "deny", h)

NoFaultProgress ==
  (UpstreamAnswers /\ [](faults = 0 /\ ~cut /\ ~DenyIssued)) => \A fp \in FPs : PassesOn(fp, "add") /\ PassesOn(fp, "once")

=============================================================================
