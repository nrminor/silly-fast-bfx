process PREPROCESS_READS_WITH_NUCLEASE {
    tag "${meta.id}"

    input:
    tuple val(meta), path(reads, stageAs: 'reads??/*'), path(enrich, stageAs: 'enrich/*'), path(deplete, stageAs: 'deplete/*')

    output:
    tuple val(meta), path('*.qc.fastq.gz'), path('*.qc.json'), env('HAS_READS'), emit: reads
    path '*.qc.settings.json', emit: settings
    path '*.qc.indexes.sha256', emit: index_checksums
    path 'versions.yml', topic: versions

    script:
    def quote = { value -> "'" + value.toString().replace("'", "'\"'\"'") + "'" }
    def read_files = reads instanceof List ? reads : [reads]
    def enrich_files = enrich instanceof List ? enrich : [enrich]
    def deplete_files = deplete instanceof List ? deplete : [deplete]
    def paired = meta.read_structure == 'paired'
    if (!(meta.read_structure in ['single', 'paired', 'interleaved'])) {
        error "Sample '${meta.id}' has an unsupported or mixed read layout. Preprocessing requires single reads or complete pairs; split mixed inputs into separate samples or use skip_preprocessing."
    }
    if (paired && (meta.r1_count < 1 || read_files.size() != 2 * meta.r1_count)) {
        error "Sample '${meta.id}' has inconsistent paired input metadata."
    }
    if (params.enrich_reference && !enrich_files) error 'Missing prepared preprocessing enrich index.'
    if (params.deplete_reference && !deplete_files) error 'Missing prepared preprocessing deplete index.'
    def inputs = paired ? [read_files.take(meta.r1_count), read_files.drop(meta.r1_count)] : [read_files]
    def producers = inputs.withIndex().collect { paths, i ->
        "gzip -cd -- ${paths.collect(quote).join(' ')} > input${i + 1}.fq &\npids=\"\$pids \$!\""
    }.join('\n')
    def ingress = paired ? '--in1 input1.fq --in2 input2.fq' : "--in input1.fq ${meta.read_structure == 'interleaved' ? '--paired' : ''}"
    def min_quality = meta.platform == 'illumina' ? params.min_read_quality_illumina : params.min_read_quality_ont
    def max_ns = params.max_read_ns == null ? '18446744073709551615' : params.max_read_ns
    def quality_args = params.preprocessing_passthrough
        ? '--passthrough'
        : "--min-length ${params.min_read_length} --max-ns ${max_ns} --min-mean-q ${min_quality}"
    def trim_args = params.preprocessing_passthrough
        ? ''
        : "--trim-min-q ${params.trim_min_quality} --min-entropy ${params.min_read_entropy} --adapter-preset ${quote.call(params.adapter_preset)}"
    def merge_arg = params.merge_pairs && meta.read_structure != 'single' ? '--merge-pairs' : ''
    def enrich_args = enrich_files ? "--enrich-index ${quote.call(enrich_files[0])} --enrich-min-hits ${params.enrich_min_hits}" : ''
    def deplete_args = deplete_files ? "--deplete-index ${quote.call(deplete_files[0])} --deplete-min-hits ${params.deplete_min_hits}" : ''
    def policy_arg = (enrich_files && deplete_files) || params.selection_policy != 'depletion-veto'
        ? "--selection-policy ${quote.call(params.selection_policy)}" : ''
    def settings_json = quote.call(groovy.json.JsonOutput.toJson([
        sample: meta,
        inputs: read_files.collect { it.toString() },
        preprocessing: [
            min_read_length: params.min_read_length,
            max_read_ns: params.max_read_ns,
            min_mean_quality: min_quality,
            trim_min_quality: params.trim_min_quality,
            min_read_entropy: params.min_read_entropy,
            adapter_preset: params.adapter_preset,
            merge_pairs: params.merge_pairs && meta.read_structure != 'single',
            preprocessing_passthrough: params.preprocessing_passthrough,
            enrich_reference: params.enrich_reference,
            deplete_reference: params.deplete_reference,
            enrich_min_hits: params.enrich_min_hits,
            deplete_min_hits: params.deplete_min_hits,
            selection_policy: params.selection_policy,
        ],
    ]))
    def index_paths = (enrich_files + deplete_files).collect(quote).join(' ')
    def checksum_code = 'import hashlib, sys\nfor path in sys.argv[1:]:\n    with open(path, "rb") as source:\n        print(hashlib.file_digest(source, "sha256").hexdigest() + "  " + path)'
    def checksum_command = "python -c ${quote.call(checksum_code)} ${index_paths}"
    """
    set -euo pipefail
    pids=''
    cleanup() {
        for pid in \$pids; do kill "\$pid" 2>/dev/null || true; done
        rm -f input1.fq input2.fq
    }
    trap cleanup EXIT
    mkfifo ${paired ? 'input1.fq input2.fq' : 'input1.fq'}
    ${producers}

    nuclease ${ingress} \\
        ${quality_args} \\
        ${trim_args} \\
        ${merge_arg} \\
        ${enrich_args} \\
        ${deplete_args} \\
        ${policy_arg} \\
        --on-invalid-input error \\
        --out '${meta.id}.qc.fastq.gz' \\
        --summary '${meta.id}.qc.json'

    for pid in \$pids; do wait "\$pid"; done
    pids=''
    printf '%s\\n' ${settings_json} > '${meta.id}.qc.settings.json'
    ${checksum_command} > '${meta.id}.qc.indexes.sha256'
    HAS_READS="\$(python -c 'import json, sys; print(str(json.load(open(sys.argv[1]))["reads_emitted"] > 0).lower())' '${meta.id}.qc.json')"
    export HAS_READS

    NUCLEASE_VERSION="\$(nuclease --version)"
    printf '"%s":\\n  nuclease: "%s"\\n  nuclease_expected_revision: "3bca664361de2e98970fc555340520dd6f59affd"\\n' \\
        '${task.process}' "\${NUCLEASE_VERSION#nuclease }" > versions.yml
    """

    stub:
    """
    printf '@stub\\nA\\n+\\nI\\n' | gzip -n > '${meta.id}.qc.fastq.gz'
    printf '{"reads_seen":1,"reads_emitted":1}\\n' > '${meta.id}.qc.json'
    printf '{}\\n' > '${meta.id}.qc.settings.json'
    touch '${meta.id}.qc.indexes.sha256'
    export HAS_READS=true
    printf '"${task.process}":\\n  nuclease: "stub"\\n' > versions.yml
    """
}
