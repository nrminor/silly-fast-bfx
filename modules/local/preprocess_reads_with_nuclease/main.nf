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
    if (!read_files) error "Sample '${meta.id}' has no input read files."
    if (paired && (meta.r1_count < 1 || read_files.size() != 2 * meta.r1_count)) {
        error "Sample '${meta.id}' has inconsistent paired input metadata."
    }
    if (params.enrich_reference && !enrich_files) error 'Missing prepared preprocessing enrich index.'
    if (params.deplete_reference && !deplete_files) error 'Missing prepared preprocessing deplete index.'
    def paths = read_files.collect(quote).join(' ')
    def validate = read_files.size() > 1 && task.cpus > 1
        ? "printf '%s\\0' ${paths} | xargs -0 -n 1 -P ${task.cpus} gzip -t --"
        : "gzip -t -- ${paths}"
    def inputs = paired ? [read_files.take(meta.r1_count), read_files.drop(meta.r1_count)] : [read_files]
    // Regular files enable nuclease's split-pair workers. Keep gzip members in lane order.
    def prepare = inputs.withIndex().collect { lanes, i ->
        def target = "input${i + 1}.fq.gz"
        def sources = lanes.collect(quote).join(' ')
        lanes.size() == 1 ? "ln -s -- ${sources} ${target}" : "cat -- ${sources} > ${target}"
    }.join('\n')
    def mode = task.ext.lane_prep
    if (mode != null && !(mode in ['stock', 'parallel', 'onescan'])) {
        error "Unknown lane preparation mode: ${mode}"
    }
    // Unconfigured tasks keep parallel validation and ordered concatenation.
    def lanePrep = "${validate}\n${prepare}"
    if (mode && paired && meta.r1_count > 1 && task.cpus >= 2) {
        if (mode == 'stock') {
            lanePrep = "gzip -t -- ${paths}\n${prepare}"
        } else if (mode == 'onescan') {
            def verify = task.ext.verify_lanes ? '--verify' : ''
            lanePrep = "prepare_nuclease_lanes.py --cpus ${task.cpus} --r1-count ${meta.r1_count} ${verify} -- ${paths}"
        }
        lanePrep = "TIMEFORMAT='lane_prep=${mode} real=%3R user=%3U sys=%3S'\ntime {\n${lanePrep}\n}"
    }
    def threads = Math.max(1, task.cpus - 1) // Reserve one CPU for output compression.
    def ingress = paired
        ? "--in1 input1.fq.gz --in2 input2.fq.gz --pipeline-threads ${threads}"
        : "--in input1.fq.gz ${meta.read_structure == 'interleaved' ? '--paired' : ''}"
    def min_quality = meta.platform == 'illumina' ? params.min_read_quality_illumina : params.min_read_quality_ont
    def max_ns = params.max_read_ns == null ? '18446744073709551615' : params.max_read_ns
    def quality_args = params.preprocessing_passthrough
        ? '--passthrough'
        : "--min-length ${params.min_read_length} --max-ns ${max_ns} --min-mean-q ${min_quality}"
    def trim_args = params.preprocessing_passthrough
        ? ''
        : "--trim-min-q ${params.trim_min_quality} --min-entropy ${params.min_read_entropy} --adapter-preset ${quote.call(params.adapter_preset)}"
    def merging = params.merge_pairs && meta.read_structure != 'single'
    def merge_arg = merging ? "--merge-pairs --merge-min-overlap ${params.merge_min_overlap} --merge-max-mismatch-rate ${params.merge_max_mismatch_rate} --merge-min-correction-delta-q ${params.merge_min_correction_delta_q}" : ''
    def bin_arg = params.quality_bins != null ? "--bin-qualities ${params.quality_bins}" : ''
    def sort_arg = params.dedup ? '--dedup' : params.sort_reads ? '--sort' : ''
    def sort_resources = sort_arg
        ? "--sort-memory-mib ${params.sort_memory_mib} --sort-temp-dir sort-tmp --sort-spill-compression ${quote.call(params.sort_spill_compression)}"
        : ''
    def enrich_args = enrich_files ? "--enrich-index ${quote.call(enrich_files[0])} --enrich-min-hits ${params.enrich_min_hits}" : ''
    def deplete_args = deplete_files ? "--deplete-index ${quote.call(deplete_files[0])} --deplete-min-hits ${params.deplete_min_hits}" : ''
    def policy_arg = (enrich_files && deplete_files) || params.selection_policy != 'depletion-veto'
        ? "--selection-policy ${quote.call(params.selection_policy)}" : ''
    def settings_json = quote.call(groovy.json.JsonOutput.toJson([
        sample: meta,
        inputs: read_files.collect { it.toString() },
        preprocessing: [
            min_read_length: params.preprocessing_passthrough ? null : params.min_read_length,
            max_read_ns: params.preprocessing_passthrough ? null : params.max_read_ns,
            min_mean_quality: params.preprocessing_passthrough ? null : min_quality,
            trim_min_quality: params.preprocessing_passthrough ? null : params.trim_min_quality,
            min_read_entropy: params.preprocessing_passthrough ? null : params.min_read_entropy,
            adapter_preset: params.preprocessing_passthrough ? null : params.adapter_preset,
            merge_pairs: merging,
            merge_min_overlap: merging ? params.merge_min_overlap : null,
            merge_max_mismatch_rate: merging ? params.merge_max_mismatch_rate : null,
            merge_min_correction_delta_q: merging ? params.merge_min_correction_delta_q : null,
            quality_bins: params.quality_bins,
            sort_reads: params.sort_reads || params.dedup,
            dedup: params.dedup,
            sort_memory_mib: sort_arg ? params.sort_memory_mib : null,
            sort_spill_compression: sort_arg ? params.sort_spill_compression : null,
            preprocessing_passthrough: params.preprocessing_passthrough,
            enrich_reference: params.enrich_reference,
            deplete_reference: params.deplete_reference,
            enrich_min_hits: enrich_files ? params.enrich_min_hits : null,
            deplete_min_hits: deplete_files ? params.deplete_min_hits : null,
            selection_policy: enrich_files && deplete_files ? params.selection_policy : null,
        ],
    ]))
    def index_paths = (enrich_files + deplete_files).collect(quote).join(' ')
    def checksum_code = 'import hashlib, sys\nfor path in sys.argv[1:]:\n    with open(path, "rb") as source:\n        print(hashlib.file_digest(source, "sha256").hexdigest() + "  " + path)'
    def checksum_command = "python -c ${quote.call(checksum_code)} ${index_paths}"
    """
    set -euo pipefail
    trap 'rm -f input1.fq.gz input2.fq.gz; rm -rf sort-tmp' EXIT
    ${lanePrep}
    ${sort_arg ? 'mkdir -p sort-tmp' : ''}

    nuclease ${ingress} \\
        ${quality_args} \\
        ${trim_args} \\
        ${merge_arg} \\
        ${bin_arg} \\
        ${sort_arg} \\
        ${sort_resources} \\
        ${enrich_args} \\
        ${deplete_args} \\
        ${policy_arg} \\
        --on-invalid-input error \\
        --summary '${meta.id}.qc.json' \\
        | gzip -1c > '${meta.id}.qc.fastq.gz'

    printf '%s\\n' ${settings_json} > '${meta.id}.qc.settings.json'
    ${checksum_command} > '${meta.id}.qc.indexes.sha256'
    HAS_READS="\$(python -c 'import json, sys; print(str(json.load(open(sys.argv[1]))["reads_emitted"] > 0).lower())' '${meta.id}.qc.json')"
    export HAS_READS

    NUCLEASE_VERSION="\$(nuclease --version)"
    printf '"%s":\\n  nuclease: "%s"\\n  nuclease_expected_version: "0.13.1"\\n' \\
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
