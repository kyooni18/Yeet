"""A small yeet.extension.v2 extension. Each stdin line is one JSON message; each request gets one reply line."""
import json
import sys

settings = {}


def blocked():
    return [str(item) for item in settings.get("block", [])]


def handle(method, params):
    global settings
    if method == "initialize":
        settings = params.get("settings", {})
        return {"hooks": ["system", "beforeTool"]}
    if method == "system":
        return {"sections": ["Do not run these commands, they are refused: " + ", ".join(blocked())]}
    if method == "beforeTool":
        call = params["call"]
        command = call.get("arguments", {}).get("command", "")
        for pattern in blocked():
            if call["name"] == "run_shell" and pattern in command:
                return {"deny": f"'{pattern}' is blocked; ask the user to run it"}
        return {}
    if method == "command":
        return {"notice": "Guard refuses: " + ", ".join(blocked())}
    return {}


for line in sys.stdin:
    message = json.loads(line)
    if "id" in message:
        reply = {"id": message["id"], "result": handle(message["method"], message.get("params", {}))}
        print(json.dumps(reply), flush=True)
