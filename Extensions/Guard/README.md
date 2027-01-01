# Guard

An example `yeet.extension.v2` extension. It refuses shell commands that contain a listed text, tells the model the
rules up front, and adds `/guard`. It is a guard rail against accidents, not a security boundary: a model can spell a
command another way. The sandbox is what confines commands.

```sh
yeet extension install Extensions/Guard
yeet extension config guard block '["git push", "npm publish"]'
yeet extension run guard
```
