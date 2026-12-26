const cp = require("child_process");
const app = require("express")();
app.get("/", (req, res) => { cp.exec("ls " + req.query.dir); res.end(); });
