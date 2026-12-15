import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const helper = fileURLToPath(new URL('../Packaging/meeting-pi-agent.mjs', import.meta.url));
const items = [
    { id: 'id-a', mention: '星河科技', kind: '公司', alternate: '' },
    { id: 'id-b', mention: '云山', kind: '组织', alternate: '云山集团' },
    { id: 'id-c', mention: '李明', kind: '人物', alternate: '李铭' }
];

function parse(reply, batch = items) {
    return spawnSync(process.execPath, [helper, '--parse-name-batch'], {
        input: JSON.stringify({ items: batch, reply }), encoding: 'utf8', timeout: 5_000
    });
}

test('parses out-of-order numbered answers and preserves exact answer text', () => {
    const result = parse('【3】最可能是「李明」，理由是常见写法。\n【1】最可能是「星河科技有限公司」，理由是企业全称。\n【2】首选名称为「云山集团」，理由是常用全称。');
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(JSON.parse(result.stdout), [
        { id: 'id-a', name: '星河科技有限公司', answer: '最可能是「星河科技有限公司」，理由是企业全称。' },
        { id: 'id-b', name: '云山集团', answer: '首选名称为「云山集团」，理由是常用全称。' },
        { id: 'id-c', name: '李明', answer: '最可能是「李明」，理由是常见写法。' }
    ]);
});

test('rejects duplicate and missing numbered answers', () => {
    assert.notEqual(parse('【1】最可能是「甲」。\n【1】最可能是「乙」。\n【2】最可能是「丙」。').status, 0);
    assert.notEqual(parse('【1】最可能是「甲」。\n【2】最可能是「乙」。').status, 0);
});

test('accepts unnumbered answer for one item and a unique natural language preference', () => {
    const single = [{ id: 'only', mention: '星河', kind: '公司', alternate: '' }];
    const result = parse('我建议用「星河科技有限公司」，这是唯一首选。', single);
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(JSON.parse(result.stdout), [
        { id: 'only', name: '星河科技有限公司', answer: '我建议用「星河科技有限公司」，这是唯一首选。' }
    ]);
    const natural = parse('【1】规范名称是星河科技有限公司，理由是官网写法。\n【2】最可能是「云山集团」。\n【3】首选为「李明」。');
    assert.equal(natural.status, 0, natural.stderr);
    assert.equal(JSON.parse(natural.stdout)[0].name, '星河科技有限公司');
});

test('rejects multiple possible answers and unclear preference', () => {
    assert.notEqual(parse('【1】最可能是「甲」或「乙」。\n【2】最可能是「乙」。\n【3】最可能是「丙」。').status, 0);
    assert.notEqual(parse('【1】「甲」和「乙」都可以。\n【2】最可能是「乙」。\n【3】最可能是「丙」。').status, 0);
});

test('rejects duplicate input IDs', () => {
    const duplicate = items.map(item => ({ ...item }));
    duplicate[1].id = duplicate[0].id;
    assert.notEqual(parse('【1】最可能是「甲」。\n【2】最可能是「乙」。\n【3】最可能是「丙」。', duplicate).status, 0);
});

test('partial answers preserve independent slots and reject invalid numbering', () => {
    function partial(reply) {
        return spawnSync(process.execPath, [helper, '--parse-name-batch'], {
            input: JSON.stringify({ items, reply, partial: true }), encoding: 'utf8', timeout: 5000
        });
    }
    const result = partial('【3】最可能是「李铭」。\n【1】无法确定。');
    assert.equal(result.status, 0);
    assert.deepEqual(JSON.parse(result.stdout).map(r => [r.id, r.name]), [['id-c', '李铭']]);
    assert.notEqual(partial('【4】最可能是「未知」。').status, 0);
    assert.notEqual(partial('【1】最可能是「甲」。\n【1】最可能是「乙」。').status, 0);
    assert.deepEqual(JSON.parse(partial('【1】不是「甲」，无法确定。\n【2】最可能是「乙」或者「丙」。').stdout), []);
});
