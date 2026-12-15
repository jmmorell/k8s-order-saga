# jetstream-full — notes (UTC)

Unplanned incident, found during drill 1 (payment-outage).

- 2026-12-13 19:42:11 last message stored in ORDERS/INVENTORY/PAYMENTS (last_ts in during-jetstream.txt): the store was full from then on.
- 19:47:09 (12-13) first [FIRING] OrdersStuckPending email in Mailpit (during-emails.txt), 5 min after the store filled. Re-sent 23:52, 03:57, 07:57; RESOLVED 08:32:48, FIRING again 08:33:48. Nobody was watching Mailpit.
- 03:45:22 earliest `publish orders.created: ... code=503 err_code=10023 description=insufficient resources` in orders logs (pod orders-6d5d944494-dsqtx; 27397 such lines by 12:10).
- 12:06 drill 1 break (PAYMENT_FAILURE_RATE "1") rolled out; `make order` returns 503.
- 12:10 (approx.) diagnosis from orders logs and /jsz; notes written 12:13:17: JetStream storage 1073741926 of max 1073741824 bytes. Streams have max_bytes -1 and max_age 7 d: ORDERS 1181575 msgs / 538355345 B, INVENTORY 646608 / 288623348 B, PAYMENTS 561424 / 246763233 B, DLQ 0. Loadgen at ~2 orders/s since cluster start (~4 d) filled the 1Gi PVC.
- 12:13:30 evidence PHASE=during captured
- 12:13:38 JetStream snapshot during-jetstream.txt (all consumers caught up; payments ack_pending 1).
- 12:14:10–12:14:37 mitigation: purged ORDERS, INVENTORY, PAYMENTS keeping the last 1000 messages each (JetStream purge API via port-forward). DLQ untouched.
- 12:14:49 make order returns order 91615a98-3e7b-40b4-ac84-61fada33011d (PENDING): publishing works again; JetStream storage 1543920 B
- 12:15:37 evidence PHASE=after captured (after-*.txt, after-jetstream.txt)
- 12:14:44 DLQ received 32 messages right after the purge (after-jetstream.txt; DLQ was 0 before). Likely handlers that failed to publish during the outage exhausted their retries and could only now dead-letter. TODO(author): inspect the DLQ messages.
- payments log: "publish to DLQ failed, will retry" for subject inventory.reserved, attempt 1961 at 12:13:56: one message was stuck retrying its dead-letter publish for the whole outage (the ack_pending 1 in during-jetstream.txt).
- 12:15:52 payments at 3/3 replicas (KEDA max), HPA target 334m/10 — see *-scaledobjects.txt for when it scaled. TODO(author): explain why KEDA scaled during/after the outage.
