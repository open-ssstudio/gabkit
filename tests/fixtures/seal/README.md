`test.key` is a published test key. It protects nothing: the sealing tests and the v2 pack fixture use it so that anyone can
read them. A real game key lives in `secrets/pack.key`, which git ignores (`docs/assets.md` "Sealing").
