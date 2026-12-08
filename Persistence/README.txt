Optional Ventoy persistence data files live here.

Use this folder for the .dat images that Ventoy persistence uses, for example:

  ubuntu-casper-rw.dat     label casper-rw     (Ubuntu)
  mint-casper-rw.dat       label casper-rw     (Linux Mint)
  mx-persist.dat           label MX-Persist    (MX Linux)
  kali-persistence.dat     label persistence   (Kali, needs / union in persistence.conf)

Ventoy creates these files with CreatePersistentImg.sh (Linux) or they can be
downloaded ready-made from the Ventoy project. Nothing is shipped in this folder,
because a persistence entry pointing at a missing file only adds a boot prompt.

To enable persistence, add a "persistence" block to ..\ventoy\ventoy.json. The
exact JSON is in ..\Documentation\README.md section 7, and the supported
distribution list is in ..\Documentation\Compatibility.md section 2.
