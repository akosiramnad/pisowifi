const fs = require('fs');
const uci = require('uci');

let config = ARGV[0];
if (!config) { print("{\"values\":{}}\n"); exit(0); }

const c = uci.cursor();
try { c.load(config); } catch (e) {}

// Collect section types from the config file
let types = {};
let content = fs.readfile('/etc/config/' + config);
if (content) {
    let lines = split(content, "\n");
    for (let i = 0; i < length(lines); i++) {
        let m = match(trim(lines[i]), /^config\s+(\S+)/);
        if (m) types[m[1]] = true;
    }
}

let values = {};
let typeNames = keys(types);
for (let t = 0; t < length(typeNames); t++) {
    let type = typeNames[t];
    c.foreach(config, type, function (s) {
        let name = s[".name"];
        let o = {};
        // copy all keys
        let ks = keys(s);
        for (let i = 0; i < length(ks); i++) {
            let k = ks[i];
            o[k] = s[k];
        }
        values[name] = o;
    });
}

let out = { values: values };
print(sprintf("%J\n", out));
