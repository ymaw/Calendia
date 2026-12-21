export type OfflineOperationKind = 'create' | 'update' | 'cancel';

import { getPendingRebaseAfterConfirmation, isExpectedQueueRevision } from './offline-revision';

export type OfflineAppointment = {
  id: string;
  owner_user_id: string;
  version: number;
  [field: string]: unknown;
};

export type PendingAppointmentOperation = {
  operationId: string;
  ownerUserId: string;
  appointmentId: string;
  kind: OfflineOperationKind;
  baseVersion: number | null;
  createdAt: string;
  payload: OfflineAppointment;
  status?: 'pending' | 'conflict';
  remoteSnapshot?: OfflineAppointment;
  remoteDeleted?: boolean;
  revision?: number;
};

type CiphertextRecord = {
  ownerUserId: string;
  id: string;
  iv: ArrayBuffer;
  ciphertext: ArrayBuffer;
  storedAt: string;
};

type EncryptedQueueRecord = {
  operationId: string;
  ownerUserId: string;
  appointmentId: string;
  kind: OfflineOperationKind;
  baseVersion: number | null;
  createdAt: string;
  iv: ArrayBuffer;
  ciphertext: ArrayBuffer;
  status?: 'pending' | 'conflict';
  remoteIv?: ArrayBuffer;
  remoteCiphertext?: ArrayBuffer;
  remoteDeleted?: boolean;
  revision: number;
};

type KeyRecord = {
  ownerUserId: string;
  key: CryptoKey;
};

const DATABASE_NAME = 'calendia-private-offline';
const DATABASE_VERSION = 1;
const APPOINTMENTS_STORE = 'appointments';
const QUEUE_STORE = 'pending-operations';
const KEYS_STORE = 'account-keys';

function requestResult<T>(request: IDBRequest<T>): Promise<T> {
  return new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(new Error('No se pudo acceder al almacenamiento local.'));
  });
}

function transactionResult(transaction: IDBTransaction): Promise<void> {
  return new Promise((resolve, reject) => {
    transaction.oncomplete = () => resolve();
    transaction.onabort = () => reject(new Error('No se pudo completar la operación local.'));
    transaction.onerror = () => reject(new Error('No se pudo completar la operación local.'));
  });
}

function openDatabase(): Promise<IDBDatabase> {
  if (typeof indexedDB === 'undefined' || !globalThis.crypto?.subtle) {
    return Promise.reject(new Error('Este navegador no permite el almacenamiento local protegido.'));
  }

  return new Promise((resolve, reject) => {
    const request = indexedDB.open(DATABASE_NAME, DATABASE_VERSION);
    request.onupgradeneeded = () => {
      const database = request.result;
      if (!database.objectStoreNames.contains(APPOINTMENTS_STORE)) {
        database.createObjectStore(APPOINTMENTS_STORE, { keyPath: ['ownerUserId', 'id'] });
      }
      if (!database.objectStoreNames.contains(QUEUE_STORE)) {
        database.createObjectStore(QUEUE_STORE, { keyPath: 'operationId' });
      }
      if (!database.objectStoreNames.contains(KEYS_STORE)) {
        database.createObjectStore(KEYS_STORE, { keyPath: 'ownerUserId' });
      }
    };
    request.onsuccess = () => {
      const database = request.result;
      database.onversionchange = () => database.close();
      resolve(database);
    };
    request.onerror = () => reject(new Error('No se pudo abrir el almacenamiento local.'));
    request.onblocked = () => reject(new Error('Cerrá otras pestañas de Calendia para actualizar el almacenamiento.'));
  });
}

async function getOrCreateAccountKey(database: IDBDatabase, ownerUserId: string): Promise<CryptoKey> {
  const readTransaction = database.transaction(KEYS_STORE, 'readonly');
  const existing = await requestResult(
    readTransaction.objectStore(KEYS_STORE).get(ownerUserId) as IDBRequest<KeyRecord | undefined>
  );
  await transactionResult(readTransaction);
  if (existing?.key) return existing.key;

  const generatedKey = await crypto.subtle.generateKey(
    { name: 'AES-GCM', length: 256 },
    false,
    ['encrypt', 'decrypt']
  );

  try {
    const writeTransaction = database.transaction(KEYS_STORE, 'readwrite');
    writeTransaction.objectStore(KEYS_STORE).add({ ownerUserId, key: generatedKey } satisfies KeyRecord);
    await transactionResult(writeTransaction);
    return generatedKey;
  } catch {
    // Otra pestaña puede haber creado la clave en paralelo. Recuperamos la clave ganadora.
    const retryTransaction = database.transaction(KEYS_STORE, 'readonly');
    const winner = await requestResult(
      retryTransaction.objectStore(KEYS_STORE).get(ownerUserId) as IDBRequest<KeyRecord | undefined>
    );
    await transactionResult(retryTransaction);
    if (!winner?.key) throw new Error('No se pudo inicializar la protección local de esta cuenta.');
    return winner.key;
  }
}

async function encryptValue(database: IDBDatabase, ownerUserId: string, value: unknown) {
  const key = await getOrCreateAccountKey(database, ownerUserId);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const plaintext = new TextEncoder().encode(JSON.stringify(value));
  const ciphertext = await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, key, plaintext);
  return { iv: iv.buffer, ciphertext };
}

async function decryptValue<T>(
  database: IDBDatabase,
  ownerUserId: string,
  iv: ArrayBuffer,
  ciphertext: ArrayBuffer
): Promise<T> {
  const key = await getOrCreateAccountKey(database, ownerUserId);
  const plaintext = await crypto.subtle.decrypt({ name: 'AES-GCM', iv }, key, ciphertext);
  return JSON.parse(new TextDecoder().decode(plaintext)) as T;
}

export class OfflineAppointmentRepository {
  private databasePromise = openDatabase();

  async saveAppointment(ownerUserId: string, appointment: OfflineAppointment): Promise<void> {
    if (!ownerUserId || appointment.owner_user_id !== ownerUserId || !appointment.id) {
      throw new Error('El turno no pertenece a la cuenta activa.');
    }
    const database = await this.databasePromise;
    const encrypted = await encryptValue(database, ownerUserId, appointment);
    const transaction = database.transaction(APPOINTMENTS_STORE, 'readwrite');
    transaction.objectStore(APPOINTMENTS_STORE).put({
      ownerUserId,
      id: appointment.id,
      ...encrypted,
      storedAt: new Date().toISOString()
    } satisfies CiphertextRecord);
    await transactionResult(transaction);
  }

  async reconcileAppointments(
    ownerUserId: string,
    remoteAppointments: OfflineAppointment[],
    pendingAppointments: OfflineAppointment[]
  ): Promise<void> {
    if (!ownerUserId) throw new Error('La cuenta activa no es válida.');
    const combined = new Map<string, OfflineAppointment>();
    for (const appointment of remoteAppointments) {
      if (appointment.owner_user_id !== ownerUserId || !appointment.id) {
        throw new Error('Se recibió un turno que no pertenece a la cuenta activa.');
      }
      combined.set(appointment.id, appointment);
    }
    for (const appointment of pendingAppointments) {
      if (appointment.owner_user_id !== ownerUserId || !appointment.id) {
        throw new Error('Se recibió un cambio local que no pertenece a la cuenta activa.');
      }
      combined.set(appointment.id, appointment);
    }

    const database = await this.databasePromise;
    const encryptedRecords = await Promise.all(
      [...combined.values()].map(async (appointment) => ({
        ownerUserId,
        id: appointment.id,
        ...await encryptValue(database, ownerUserId, appointment),
        storedAt: new Date().toISOString()
      } satisfies CiphertextRecord))
    );

    // Leemos la cola y reemplazamos la caché dentro de la misma transacción.
    // Así, un guardado offline que se haya confirmado antes de esta transacción
    // no desaparece aunque haya ocurrido después de que la UI leyera la cola.
    const transaction = database.transaction(
      [APPOINTMENTS_STORE, QUEUE_STORE],
      'readwrite'
    );
    const store = transaction.objectStore(APPOINTMENTS_STORE);
    const queueRequest = transaction.objectStore(QUEUE_STORE).getAll() as IDBRequest<EncryptedQueueRecord[]>;
    const range = IDBKeyRange.bound([ownerUserId, ''], [ownerUserId, '\uffff']);
    const cursorRequest = store.openCursor(range);
    let queueRecords: EncryptedQueueRecord[] | null = null;
    let cursorFinished = false;
    let replacementWritten = false;

    const writeReplacement = () => {
      if (!cursorFinished || !queueRecords || replacementWritten) return;
      replacementWritten = true;
      for (const record of encryptedRecords) store.put(record);
      for (const pending of queueRecords) {
        if (pending.ownerUserId !== ownerUserId) continue;
        store.put({
          ownerUserId,
          id: pending.appointmentId,
          iv: pending.iv,
          ciphertext: pending.ciphertext,
          storedAt: new Date().toISOString()
        } satisfies CiphertextRecord);
      }
    };

    queueRequest.onsuccess = () => {
      queueRecords = queueRequest.result;
      writeReplacement();
    };
    cursorRequest.onsuccess = () => {
      const cursor = cursorRequest.result;
      if (cursor) {
        cursor.delete();
        cursor.continue();
      } else {
        cursorFinished = true;
        writeReplacement();
      }
    };
    await transactionResult(transaction);
  }

  async savePendingAppointment(operation: PendingAppointmentOperation): Promise<void> {
    if (!operation.ownerUserId ||
        operation.payload.owner_user_id !== operation.ownerUserId ||
        operation.payload.id !== operation.appointmentId) {
      throw new Error('La operación no pertenece a la cuenta activa.');
    }

    const database = await this.databasePromise;
    // El cifrado ocurre antes de abrir la transacción: Web Crypto es asíncrono
    // y una transacción IndexedDB no debe quedar inactiva mientras se cifra.
    const encryptedAppointment = await encryptValue(
      database, operation.ownerUserId, operation.payload
    );
    const encryptedOperation = await encryptValue(
      database, operation.ownerUserId, operation.payload
    );

    const transaction = database.transaction(
      [APPOINTMENTS_STORE, QUEUE_STORE],
      'readwrite'
    );
    const appointments = transaction.objectStore(APPOINTMENTS_STORE);
    const queue = transaction.objectStore(QUEUE_STORE);
    const existingRequest = queue.getAll() as IDBRequest<EncryptedQueueRecord[]>;

    existingRequest.onsuccess = () => {
      const existing = existingRequest.result.find((record) =>
        record.ownerUserId === operation.ownerUserId &&
        record.appointmentId === operation.appointmentId
      );

      appointments.put({
        ownerUserId: operation.ownerUserId,
        id: operation.appointmentId,
        ...encryptedAppointment,
        storedAt: new Date().toISOString()
      } satisfies CiphertextRecord);

      queue.put({
        operationId: existing?.operationId ?? operation.operationId,
        ownerUserId: operation.ownerUserId,
        appointmentId: operation.appointmentId,
        // Una alta pendiente absorbe las ediciones/cancelaciones posteriores.
        kind: existing?.kind === 'create' ? 'create' : operation.kind,
        baseVersion: existing ? existing.baseVersion : operation.baseVersion,
        createdAt: existing?.createdAt ?? operation.createdAt,
        status: existing?.status ?? 'pending',
        remoteDeleted: existing?.remoteDeleted ?? false,
        revision: (existing?.revision ?? 0) + 1,
        ...(existing?.remoteIv && existing.remoteCiphertext ? {
          remoteIv: existing.remoteIv,
          remoteCiphertext: existing.remoteCiphertext
        } : {}),
        ...encryptedOperation
      } satisfies EncryptedQueueRecord);
    };

    await transactionResult(transaction);
  }

  async listAppointments(ownerUserId: string): Promise<OfflineAppointment[]> {
    if (!ownerUserId) return [];
    const database = await this.databasePromise;
    const transaction = database.transaction(APPOINTMENTS_STORE, 'readonly');
    const range = IDBKeyRange.bound([ownerUserId, ''], [ownerUserId, '\uffff']);
    const records = await requestResult(
      transaction.objectStore(APPOINTMENTS_STORE).getAll(range) as IDBRequest<CiphertextRecord[]>
    );
    await transactionResult(transaction);
    return Promise.all(records.map((record) =>
      decryptValue<OfflineAppointment>(database, ownerUserId, record.iv, record.ciphertext)
    ));
  }

  async enqueue(operation: PendingAppointmentOperation): Promise<void> {
    if (!operation.ownerUserId || operation.payload.owner_user_id !== operation.ownerUserId) {
      throw new Error('La operación no pertenece a la cuenta activa.');
    }
    const database = await this.databasePromise;
    const encrypted = await encryptValue(database, operation.ownerUserId, operation.payload);
    const transaction = database.transaction(QUEUE_STORE, 'readwrite');
    const store = transaction.objectStore(QUEUE_STORE);
    const getAll = store.getAll() as IDBRequest<EncryptedQueueRecord[]>;
    getAll.onsuccess = () => {
      const existing = getAll.result.find((record) =>
        record.ownerUserId === operation.ownerUserId &&
        record.appointmentId === operation.appointmentId
      );
      store.put({
        operationId: existing?.operationId ?? operation.operationId,
        ownerUserId: operation.ownerUserId,
        appointmentId: operation.appointmentId,
        // Una alta pendiente absorbe las ediciones/cancelaciones posteriores.
        kind: existing?.kind === 'create' ? 'create' : operation.kind,
        baseVersion: existing ? existing.baseVersion : operation.baseVersion,
        createdAt: existing?.createdAt ?? operation.createdAt,
        revision: (existing?.revision ?? 0) + 1,
        ...encrypted
      } satisfies EncryptedQueueRecord);
    };
    await transactionResult(transaction);
  }

  async listPending(ownerUserId: string): Promise<PendingAppointmentOperation[]> {
    if (!ownerUserId) return [];
    const database = await this.databasePromise;
    const transaction = database.transaction(QUEUE_STORE, 'readonly');
    const records = await requestResult(
      transaction.objectStore(QUEUE_STORE).getAll() as IDBRequest<EncryptedQueueRecord[]>
    );
    await transactionResult(transaction);
    const owned = records
      .filter((record) => record.ownerUserId === ownerUserId)
      .sort((a, b) => a.createdAt.localeCompare(b.createdAt));
    return Promise.all(owned.map(async (record) => ({
      operationId: record.operationId,
      ownerUserId: record.ownerUserId,
      appointmentId: record.appointmentId,
      kind: record.kind,
      baseVersion: record.baseVersion,
      createdAt: record.createdAt,
      status: record.status ?? 'pending',
      payload: await decryptValue<OfflineAppointment>(
        database, ownerUserId, record.iv, record.ciphertext
      ),
      ...(record.remoteIv && record.remoteCiphertext ? {
        remoteSnapshot: await decryptValue<OfflineAppointment>(
          database, ownerUserId, record.remoteIv, record.remoteCiphertext
        )
      } : {}),
      remoteDeleted: record.remoteDeleted ?? false,
      revision: record.revision ?? 1
    })));
  }

  async completePending(
    ownerUserId: string,
    operation: PendingAppointmentOperation,
    confirmed: OfflineAppointment
  ): Promise<boolean> {
    if (confirmed.owner_user_id !== ownerUserId || operation.ownerUserId !== ownerUserId) {
      throw new Error('El turno confirmado no pertenece a la cuenta activa.');
    }
    const database = await this.databasePromise;
    const encrypted = await encryptValue(database, ownerUserId, confirmed);
    const transaction = database.transaction([APPOINTMENTS_STORE, QUEUE_STORE], 'readwrite');
    const queue = transaction.objectStore(QUEUE_STORE);
    const request = queue.get(operation.operationId) as IDBRequest<EncryptedQueueRecord | undefined>;
    let completed = false;
    request.onsuccess = () => {
      const current = request.result;
      if (!current || current.ownerUserId !== ownerUserId) return;
      const rebase = getPendingRebaseAfterConfirmation(
        current.kind,
        current.revision,
        operation.revision ?? 1,
        confirmed.version
      );
      if (rebase) {
        // La petición anterior llegó al servidor, pero la cola ya contiene
        // una edición más nueva. La continuamos desde la versión confirmada.
        queue.put({ ...current, ...rebase } satisfies EncryptedQueueRecord);
        return;
      }
      transaction.objectStore(APPOINTMENTS_STORE).put({
        ownerUserId,
        id: confirmed.id,
        ...encrypted,
        storedAt: new Date().toISOString()
      } satisfies CiphertextRecord);
      queue.delete(operation.operationId);
      completed = true;
    };
    await transactionResult(transaction);
    return completed;
  }

  async removePending(ownerUserId: string, operationId: string): Promise<void> {
    const database = await this.databasePromise;
    const transaction = database.transaction(QUEUE_STORE, 'readwrite');
    const store = transaction.objectStore(QUEUE_STORE);
    const existing = await requestResult(
      store.get(operationId) as IDBRequest<EncryptedQueueRecord | undefined>
    );
    if (existing?.ownerUserId === ownerUserId) store.delete(operationId);
    await transactionResult(transaction);
  }

  async markConflict(
    ownerUserId: string,
    operationId: string,
    remoteSnapshot: OfflineAppointment,
    expectedRevision?: number
  ): Promise<void> {
    if (remoteSnapshot.owner_user_id !== ownerUserId) {
      throw new Error('El turno remoto no pertenece a la cuenta activa.');
    }
    const database = await this.databasePromise;
    const encryptedRemote = await encryptValue(database, ownerUserId, remoteSnapshot);
    const transaction = database.transaction(QUEUE_STORE, 'readwrite');
    const store = transaction.objectStore(QUEUE_STORE);
    const request = store.get(operationId) as IDBRequest<EncryptedQueueRecord | undefined>;
    request.onsuccess = () => {
      const existing = request.result;
      if (!existing || existing.ownerUserId !== ownerUserId ||
          !isExpectedQueueRevision(existing.revision, expectedRevision)) return;
      store.put({
        ...existing,
        status: 'conflict',
        remoteIv: encryptedRemote.iv,
        remoteCiphertext: encryptedRemote.ciphertext
      } satisfies EncryptedQueueRecord);
    };
    await transactionResult(transaction);
  }

  async markRemoteDeletionConflict(ownerUserId: string, operationId: string, expectedRevision?: number): Promise<void> {
    const database = await this.databasePromise;
    const transaction = database.transaction(QUEUE_STORE, 'readwrite');
    const store = transaction.objectStore(QUEUE_STORE);
    const request = store.get(operationId) as IDBRequest<EncryptedQueueRecord | undefined>;
    request.onsuccess = () => {
      const existing = request.result;
      if (!existing || existing.ownerUserId !== ownerUserId ||
          (expectedRevision !== undefined && (existing.revision ?? 1) !== expectedRevision)) return;
      store.put({ ...existing, status: 'conflict', remoteDeleted: true, remoteIv: undefined, remoteCiphertext: undefined } satisfies EncryptedQueueRecord);
    };
    await transactionResult(transaction);
  }

  async resolveConflict(
    ownerUserId: string,
    operationId: string,
    resolution: 'keep-local' | 'use-remote'
  ): Promise<void> {
    const database = await this.databasePromise;
    const readTransaction = database.transaction(QUEUE_STORE, 'readonly');
    const record = await requestResult(
      readTransaction.objectStore(QUEUE_STORE).get(operationId) as IDBRequest<EncryptedQueueRecord | undefined>
    );
    await transactionResult(readTransaction);
    if (!record || record.ownerUserId !== ownerUserId || record.status !== 'conflict' ||
        (!record.remoteDeleted && (!record.remoteIv || !record.remoteCiphertext))) {
      throw new Error('No encontramos el conflicto para resolverlo.');
    }

    // Resolver/cifrar antes de abrir la transacción: Web Crypto puede ceder el
    // control y dejar inactiva una transacción IndexedDB abierta.
    const remote = record.remoteDeleted ? null : await decryptValue<OfflineAppointment>(
      database, ownerUserId, record.remoteIv!, record.remoteCiphertext!
    );
    const encryptedRemote = resolution === 'use-remote' && remote
      ? await encryptValue(database, ownerUserId, remote)
      : null;
    const restoredLocal = resolution === 'keep-local' && record.remoteDeleted
      ? {
          ...await decryptValue<OfflineAppointment>(
            database, ownerUserId, record.iv, record.ciphertext
          ),
          version: 1
        }
      : null;
    const encryptedRestoredLocal = restoredLocal
      ? await encryptValue(database, ownerUserId, restoredLocal)
      : null;

    const transaction = database.transaction(
      [APPOINTMENTS_STORE, QUEUE_STORE],
      'readwrite'
    );
    const queue = transaction.objectStore(QUEUE_STORE);
    if (resolution === 'use-remote') {
      if (remote && encryptedRemote) {
        transaction.objectStore(APPOINTMENTS_STORE).put({ ownerUserId, id: remote.id, ...encryptedRemote, storedAt: new Date().toISOString() } satisfies CiphertextRecord);
      } else if (record.remoteDeleted) {
        transaction.objectStore(APPOINTMENTS_STORE).delete([ownerUserId, record.appointmentId]);
      }
      queue.delete(operationId);
    } else {
      if (record.remoteDeleted && restoredLocal && encryptedRestoredLocal) {
        transaction.objectStore(APPOINTMENTS_STORE).put({
          ownerUserId,
          id: record.appointmentId,
          ...encryptedRestoredLocal,
          storedAt: new Date().toISOString()
        } satisfies CiphertextRecord);
      }
      queue.put({
        ...record,
        kind: record.remoteDeleted ? 'create' : record.kind,
        baseVersion: record.remoteDeleted ? null : remote!.version,
        status: 'pending',
        remoteDeleted: false,
        remoteIv: undefined,
        remoteCiphertext: undefined,
        ...(encryptedRestoredLocal ?? {})
      } satisfies EncryptedQueueRecord);
    }
    await transactionResult(transaction);
  }

  async clearAccount(ownerUserId: string): Promise<void> {
    if (!ownerUserId) return;
    const database = await this.databasePromise;
    const transaction = database.transaction(
      [APPOINTMENTS_STORE, QUEUE_STORE, KEYS_STORE],
      'readwrite'
    );
    const appointments = transaction.objectStore(APPOINTMENTS_STORE);
    const range = IDBKeyRange.bound([ownerUserId, ''], [ownerUserId, '\uffff']);
    const appointmentCursor = appointments.openCursor(range);
    appointmentCursor.onsuccess = () => {
      const cursor = appointmentCursor.result;
      if (cursor) {
        cursor.delete();
        cursor.continue();
      }
    };

    const queue = transaction.objectStore(QUEUE_STORE);
    const queueCursor = queue.openCursor();
    queueCursor.onsuccess = () => {
      const cursor = queueCursor.result;
      if (cursor) {
        if ((cursor.value as EncryptedQueueRecord).ownerUserId === ownerUserId) cursor.delete();
        cursor.continue();
      }
    };
    transaction.objectStore(KEYS_STORE).delete(ownerUserId);
    await transactionResult(transaction);
  }

  async close(): Promise<void> {
    const database = await this.databasePromise;
    database.close();
  }
}

export const offlineAppointments = new OfflineAppointmentRepository();
