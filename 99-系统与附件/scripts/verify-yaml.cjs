'use strict';

const fs = require('fs');

function fail(message) {
  process.stderr.write(`${message}\n`);
  process.exit(2);
}

if (process.argv.length !== 4) {
  fail('Usage: node verify-yaml.cjs <js-yaml-path> <request-json-path>');
}

const parserPath = process.argv[2];
const requestPath = process.argv[3];
const yaml = require(parserPath);
const request = JSON.parse(fs.readFileSync(requestPath, 'utf8'));
const results = [];

for (const item of request) {
  const result = {
    path: item.displayPath,
    kind: item.kind,
    hasDocument: true,
    data: null,
    error: null,
    line: null,
    column: null,
  };

  try {
    let source = fs.readFileSync(item.path, 'utf8').replace(/^\uFEFF/, '');
    let lineOffset = 0;

    if (item.kind === 'markdown') {
      const lines = source.split(/\r?\n/);
      if (lines[0] !== '---') {
        result.hasDocument = false;
        results.push(result);
        continue;
      }

      const end = lines.indexOf('---', 1);
      if (end < 0) {
        throw new Error('Frontmatter closing delimiter is missing');
      }
      source = lines.slice(1, end).join('\n');
      lineOffset = 1;
    }

    const parsed = yaml.load(source, {
      schema: yaml.CORE_SCHEMA,
      json: false,
    });
    if (parsed !== null && parsed !== undefined &&
        (typeof parsed !== 'object' || Array.isArray(parsed))) {
      throw new Error('YAML document root must be a mapping');
    }
    result.data = parsed || {};
  } catch (error) {
    result.error = error.reason || error.message || 'Unknown YAML parse error';
    if (error.mark) {
      result.line = error.mark.line + 1 + (item.kind === 'markdown' ? 1 : 0);
      result.column = error.mark.column + 1;
    }
  }

  results.push(result);
}

process.stdout.write(JSON.stringify(results));
