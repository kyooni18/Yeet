"""Turns a captured Rust Remote message stream into projection fixtures for Tests/YeetGatewayTests.

Usage: python3 Scripts/gateway-fixtures.py capture.json out.json

The stream is replayed as the web client's store replays it (snapshot, state_update patches, conversation events), and
each distinct ui_* message is paired with the BridgeState in effect when it arrived. Swift projections take that state
and must produce the same view.
"""
import copy, json, sys

messages = json.load(open(sys.argv[1]))
state = None
fixtures, seen = [], set()

def upsert(entry):
    if state.get("conversation") is None: state["conversation"] = []
    conversation = state["conversation"]
    for index, existing in enumerate(conversation):
        if existing["id"] == entry["id"]:
            conversation[index] = entry
            return
    conversation.append(entry)

for message in messages:
    kind = message["type"]
    if kind == "snapshot":
        state = copy.deepcopy(message["state"])
    elif state is None:
        continue
    elif kind == "state_update":
        state.update(message["patch"])
        state["conversation_revision"] = message["revision"]
    elif kind in ("conversation_entry", "tool_update", "activity_update"):
        upsert(message["entry"])
        state["conversation_revision"] = message["revision"]
    elif kind == "conversation_reset":
        state["conversation"] = message["conversation"]
        state["conversation_revision"] = message["revision"]
    elif kind == "assistant_delta":
        state["active_assistant_entry_id"] = message.get("entry_id")
        state["active_assistant_text"] = message["content"] if message["reset"] else state.get("active_assistant_text", "") + message["delta"]
    elif kind.startswith("ui_"):
        revision_key = next((key for key in message if key.endswith("_revision")), None)
        view = message.get("view", message.get("views"))
        key = (kind, json.dumps(view, sort_keys=True), json.dumps(message.get("state"), sort_keys=True))
        if key in seen:
            continue
        seen.add(key)
        fixtures.append({"state": copy.deepcopy(state), "message": message})

json.dump(fixtures, open(sys.argv[2], "w"))
print(len(fixtures), "fixtures")
