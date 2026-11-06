include { PREPROCESS_READS_WITH_NUCLEASE } from '../../../modules/local/preprocess_reads_with_nuclease'

workflow PREPROCESS_READS {
    take:
    input_reads
    indexes

    main:
    if (params.skip_preprocessing) {
        ch_reads = input_reads
        ch_summaries = channel.empty()
    } else {
        ch_indexes = params.enrich_reference || params.deplete_reference
            ? indexes
                .map { reference, index -> tuple(reference.qc_role, index) }
                .toList()
                .map { entries -> entries.collectEntries { role, index -> [(role): index] } }
            : channel.value([:])

        ch_jobs = input_reads.combine(ch_indexes).map { meta, reads, selection ->
            tuple(meta, reads, selection.enrich ? [selection.enrich] : [], selection.deplete ? [selection.deplete] : [])
        }

        PREPROCESS_READS_WITH_NUCLEASE(ch_jobs)

        ch_reads = PREPROCESS_READS_WITH_NUCLEASE.out.reads
            .filter { meta, reads, summary, has_reads -> has_reads == 'true' }
            .map { meta, reads, summary, has_reads ->
                // Downstream analyses consume independent records, including retained mates.
                tuple(meta + [read_structure: 'single', r1_count: 1], [reads])
            }
        ch_summaries = PREPROCESS_READS_WITH_NUCLEASE.out.reads
            .map { meta, reads, summary, has_reads -> tuple(meta, summary) }
    }

    emit:
    reads = ch_reads
    summaries = ch_summaries
}
