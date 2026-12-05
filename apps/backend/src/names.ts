/** Production keeps the names Alchemy v1 created, so v2 adopts those resources instead of replacing them. */
export const productionStage = 'production'

export const physicalName = (base: string, stage: string) =>
  stage === productionStage ? base : `${base}-${stage}`
