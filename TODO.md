# TODO

- Define the FIS spot-interruption experiment template in CDK with tag-based
  targeting (`resourceTags: {app: minecraft}`) so it follows the current
  instance automatically. Then delete the three console-created templates
  (`EXT9azDDAHDWaWZkC`, `EXT9iu2ywz24sMvWU`, `EXTB5WZ5egMTjmHsn`) and drop
  the ARN-rewrite step from the `interrupt` Makefile target.
- Send a notification to players when doing `make roll`. Perhaps a 60second warning?
- Trigger backup at the same time as the 60s warning, so we don'y have to wait longer
