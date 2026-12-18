import { mount } from 'svelte';
import App from './App.svelte';
import { loadUserProfile } from './core/storage/localStoragePrefs';
import './index.css';
import { installAudioOutputRouter } from './rtc/audioOutputRouter';

const initialProfile = loadUserProfile();
installAudioOutputRouter(initialProfile.outputDeviceId);

mount(App, {
  target: document.getElementById('app')!,
});
